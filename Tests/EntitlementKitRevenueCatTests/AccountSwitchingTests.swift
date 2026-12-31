import EntitlementKitCore
import Foundation
import Testing
@testable import EntitlementKitRevenueCat

private struct Offline: Error {}

/// Stands in for the RevenueCat SDK: each App User ID has its own status.
@MainActor
private final class FakeBackend: CustomerBackend {
    var isConfigured = false
    var appUserID = ""
    var statuses: [String: EntitlementStatus] = [:]
    var configuredIDs: [String] = []
    var isOffline = false
    /// IDs whose `logIn` or status fetch waits for `release()`.
    var held: Set<String> = []
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var change: AsyncStream<Void>.Continuation?

    var waitingCount: Int { waiting.count }

    func configure(apiKey: String, appUserID: String) {
        isConfigured = true
        self.appUserID = appUserID
        configuredIDs.append(appUserID)
    }

    func changes() -> AsyncStream<Void> {
        AsyncStream { change = $0 }
    }

    func emitChange() { change?.yield() }

    func cachedStatus() -> EntitlementStatus? { statuses[appUserID] ?? .free }

    func status(fetchingCurrent: Bool) async throws -> EntitlementStatus {
        let requested = appUserID
        let answer = statuses[requested] ?? .free
        await hold(requested)
        if isOffline { throw Offline() }
        return answer
    }

    func logIn(_ appUserID: String) async throws -> EntitlementStatus {
        await hold(appUserID)
        if isOffline { throw Offline() }
        self.appUserID = appUserID
        return statuses[appUserID] ?? .free
    }

    func logOut() async throws {
        appUserID = "$RCAnonymousID:\(UUID().uuidString)"
    }

    private func hold(_ id: String) async {
        guard held.contains(id) else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        held = []
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

private final class MemoryStatusStore: EntitlementStatusStoring, @unchecked Sendable {
    var status: EntitlementStatus?
    func readStatus() -> EntitlementStatus? { status }
    func writeStatus(_ status: EntitlementStatus) { self.status = status }
}

private final class MemoryIdentity: InstallationIdentityUpdating, @unchecked Sendable {
    var id: String
    init(_ id: String) { self.id = id }
    func appUserID() -> String { id }
    func replaceAppUserID(_ appUserID: String) throws { id = appUserID }
}

private struct FixedIdentity: InstallationIdentifying {
    func appUserID() -> String { "install" }
}

private let pro = EntitlementStatus.subscribed(
    planID: "annual", expiresAt: Date(timeIntervalSince1970: 4_000_000_000), willRenew: true)

@MainActor
private struct Harness {
    let backend = FakeBackend()
    let store = MemoryStatusStore()
    let identity: MemoryIdentity
    let gateway: RevenueCatEntitlementGateway

    init(id: String = "install", cached: EntitlementStatus? = nil) {
        identity = MemoryIdentity(id)
        store.status = cached
        gateway = RevenueCatEntitlementGateway(
            apiKey: "key", entitlementID: "pro", lifetimePlanIDs: [],
            identity: identity, statusStore: store, backend: backend)
    }

    func until(_ condition: () -> Bool) async {
        while !condition() { await Task.yield() }
    }
}

@Suite("Account switching", .timeLimit(.minutes(1)))
@MainActor
struct AccountSwitchingTests {
    @Test("log in adopts the account, its status, and persists both")
    func logIn() async {
        let h = Harness()
        h.backend.statuses["account"] = pro
        await h.gateway.configure()

        #expect(await h.gateway.logIn(appUserID: "account") == .loggedIn(pro))
        #expect(h.gateway.status == pro)
        #expect(h.identity.id == "account")
        #expect(h.store.status == pro)
    }

    @Test("a failed log in leaves the previous identity and status")
    func failedLogIn() async {
        let h = Harness()
        h.backend.statuses["install"] = pro
        await h.gateway.configure()
        h.backend.isOffline = true

        #expect(await h.gateway.logIn(appUserID: "account") == .failed(.providerError))
        #expect(h.gateway.status == pro)
        #expect(h.identity.id == "install")
        #expect(h.store.status == pro)
    }

    @Test("log out is free at once, offline, with a new anonymous identity")
    func logOut() async {
        let h = Harness(id: "account", cached: pro)
        h.backend.statuses["account"] = pro
        await h.gateway.configure()
        h.backend.isOffline = true

        await h.gateway.logOut()

        #expect(h.gateway.status == .free)
        #expect(h.store.status == .free)
        #expect(AnonymousAppUserID.matches(h.identity.id))
    }

    @Test("an offline relaunch keeps the account and its cached status")
    func offlineRelaunch() async {
        let h = Harness(id: "account", cached: pro)
        h.backend.isOffline = true

        await h.gateway.configure()

        #expect(h.gateway.status == pro)
        #expect(h.backend.configuredIDs == ["account"])
    }

    @Test("switching accounts never carries status across")
    func switching() async {
        let h = Harness()
        h.backend.statuses["first"] = pro
        await h.gateway.configure()
        _ = await h.gateway.logIn(appUserID: "first")

        #expect(await h.gateway.logIn(appUserID: "second") == .loggedIn(.free))
        #expect(h.gateway.status == .free)
        #expect(h.store.status == .free)
    }

    @Test("a late result for the old customer is dropped")
    func lateResult() async {
        let h = Harness(id: "old")
        h.backend.statuses["old"] = pro
        h.backend.held = ["old"]
        let configuring = Task { await h.gateway.configure() }
        await h.until { h.backend.waitingCount == 1 }

        h.backend.held = []
        _ = await h.gateway.logIn(appUserID: "new")
        h.backend.release()
        await configuring.value

        #expect(h.gateway.status == .free)
    }

    @Test("logging out during a log in wins")
    func logOutDuringLogIn() async {
        let h = Harness()
        h.backend.statuses["account"] = pro
        await h.gateway.configure()
        h.backend.held = ["account"]
        let login = Task { await h.gateway.logIn(appUserID: "account") }
        await h.until { h.backend.waitingCount == 1 }

        let logout = Task { await h.gateway.logOut() }
        await h.until { h.store.status == .free }
        h.backend.release()

        #expect(await login.value == .failed(.superseded))
        await logout.value
        #expect(h.gateway.status == .free)
        #expect(AnonymousAppUserID.matches(h.identity.id))
        #expect(AnonymousAppUserID.matches(h.backend.appUserID))
    }

    @Test("an identity that cannot change refuses log in")
    func fixedIdentity() async {
        let backend = FakeBackend()
        let gateway = RevenueCatEntitlementGateway(
            apiKey: "key", entitlementID: "pro", lifetimePlanIDs: [],
            identity: FixedIdentity(), statusStore: nil, backend: backend)
        await gateway.configure()

        #expect(await gateway.logIn(appUserID: "account") == .failed(.identityCannotPersist))
        #expect(backend.appUserID == "install")
    }
}
