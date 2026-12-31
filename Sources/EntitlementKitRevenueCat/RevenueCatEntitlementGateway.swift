import Combine
import EntitlementKitCore
import Foundation
import RevenueCat

public enum RedemptionFailure: Equatable, Sendable {
    case invalidToken
    case purchaseBelongsToOtherUser
    case expired
    case providerError
}

public enum RedemptionResult: Equatable, Sendable {
    case notRedemptionURL
    case redeemed(EntitlementStatus)
    case failed(RedemptionFailure)
}

public enum ActivationFailure: Equatable, Sendable {
    case malformedCode
    case unknownCode
    case noEntitlement
    case identityCannotPersist
    case providerError
}

public enum ActivationResult: Equatable, Sendable {
    case activated(EntitlementStatus)
    case failed(ActivationFailure)
}

public enum LogInFailure: Equatable, Sendable {
    case invalidAppUserID
    /// The gateway was built with an identity that cannot adopt another ID.
    case identityCannotPersist
    /// A later `logIn` or `logOut` call replaced this one.
    case superseded
    case providerError
}

public enum LogInResult: Equatable, Sendable {
    case loggedIn(EntitlementStatus)
    case failed(LogInFailure)
}

@MainActor
public final class RevenueCatEntitlementGateway: ObservableObject {
    @Published public private(set) var status: EntitlementStatus = .free

    private let apiKey: String
    private let entitlementID: String
    private let lifetimePlanIDs: Set<String>
    private let identity: any InstallationIdentifying
    private let statusStore: (any EntitlementStatusStoring)?
    private let backend: any CustomerBackend
    private var listenerTask: Task<Void, Never>?

    /// Counts identity changes, so a late result for a previous customer can
    /// be recognised and dropped.
    private var generation = 0
    /// The customer whose status may be published. `nil` while switching.
    private var publishedAppUserID: String?
    private var lastSwitch: Task<Void, Never>?

    /// The App User ID this installation is using.
    public var appUserID: String { identity.appUserID() }

    public convenience init(
        apiKey: String,
        entitlementID: String,
        lifetimePlanIDs: Set<String> = [],
        identity: any InstallationIdentifying,
        statusStore: (any EntitlementStatusStoring)? = nil
    ) {
        self.init(
            apiKey: apiKey,
            entitlementID: entitlementID,
            lifetimePlanIDs: lifetimePlanIDs,
            identity: identity,
            statusStore: statusStore,
            backend: RevenueCatCustomerBackend(entitlementID: entitlementID, lifetimePlanIDs: lifetimePlanIDs)
        )
    }

    init(
        apiKey: String,
        entitlementID: String,
        lifetimePlanIDs: Set<String>,
        identity: any InstallationIdentifying,
        statusStore: (any EntitlementStatusStoring)?,
        backend: any CustomerBackend
    ) {
        self.backend = backend
        self.apiKey = apiKey
        self.entitlementID = entitlementID
        self.lifetimePlanIDs = lifetimePlanIDs
        self.identity = identity
        self.statusStore = statusStore
        self.status = statusStore?.readStatus()?.resolved() ?? .free
    }

    public func configure() async {
        guard !apiKey.isEmpty, !apiKey.hasPrefix("YOUR_") else { return }
        backend.configure(apiKey: apiKey, appUserID: identity.appUserID())
        publishedAppUserID = backend.appUserID
        let changes = backend.changes()
        listenerTask = Task { [weak self] in
            for await _ in changes {
                guard let self else { return }
                applyCachedStatus()
            }
        }
        let started = generation
        if let current = try? await backend.status(fetchingCurrent: false) {
            apply(current, ifStillAt: started)
        }
    }

    /// Fetches the current customer's status from RevenueCat, bypassing the
    /// SDK cache. Returns `false` when it could not be fetched, in which case
    /// `status` is unchanged.
    @discardableResult
    public func refresh() async -> Bool {
        guard backend.isConfigured else { return false }
        let started = generation
        guard let current = try? await backend.status(fetchingCurrent: true) else { return false }
        return apply(current, ifStillAt: started)
    }

    /// Switches this installation to `appUserID`, such as a signed-in account.
    ///
    /// The ID is persisted, so later launches use it, including offline. On
    /// failure the previous identity and status are left as they were.
    public func logIn(appUserID: String) async -> LogInResult {
        let target = appUserID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return .failed(.invalidAppUserID) }
        guard let updatingIdentity = identity as? any InstallationIdentityUpdating else {
            return .failed(.identityCannotPersist)
        }
        guard backend.isConfigured else { return .failed(.providerError) }
        generation += 1
        let requested = generation
        return await serialized { [self] in
            guard requested == generation else { return .failed(.superseded) }
            let previous = identity.appUserID()
            publishedAppUserID = nil
            do {
                let resolved = try await backend.logIn(target)
                guard requested == generation else { return .failed(.superseded) }
                // Never leave one customer's cached status beside another's ID.
                if previous != target { updateStatus(.free) }
                do {
                    try updatingIdentity.replaceAppUserID(target)
                } catch {
                    await restoreIdentity(previous)
                    return .failed(.identityCannotPersist)
                }
                publishedAppUserID = target
                updateStatus(resolved)
                return .loggedIn(resolved)
            } catch {
                // An earlier, superseded switch may have moved the SDK.
                await restoreIdentity(previous)
                return .failed(.providerError)
            }
        }
    }

    /// Leaves the current customer for a fresh anonymous one. `status` becomes
    /// `.free` at once, and this works offline.
    public func logOut() async {
        generation += 1
        publishedAppUserID = nil
        updateStatus(.free)
        await serialized { [self] in
            if backend.isConfigured {
                try? await backend.logOut()
            }
            // If the SDK could not log out, a new ID still takes effect at the
            // next `configure()`.
            let next = backend.isConfigured && AnonymousAppUserID.matches(backend.appUserID)
                ? backend.appUserID
                : UUID().uuidString.lowercased()
            try? (identity as? any InstallationIdentityUpdating)?.replaceAppUserID(next)
            publishedAppUserID = identity.appUserID()
        }
    }

    private func restoreIdentity(_ appUserID: String) async {
        if backend.appUserID != appUserID {
            _ = try? await backend.logIn(appUserID)
        }
        publishedAppUserID = appUserID
    }

    /// Runs identity changes one at a time, in the order they were requested.
    private func serialized<T: Sendable>(_ operation: @escaping @MainActor () async -> T) async -> T {
        let previous = lastSwitch
        let task = Task { @MainActor in
            await previous?.value
            return await operation()
        }
        lastSwitch = Task { _ = await task.value }
        return await task.value
    }

    private func applyCachedStatus() {
        guard publishedAppUserID == backend.appUserID, let current = backend.cachedStatus() else { return }
        updateStatus(current)
    }

    @discardableResult
    private func apply(_ newStatus: EntitlementStatus, ifStillAt requested: Int) -> Bool {
        guard requested == generation, publishedAppUserID == backend.appUserID else { return false }
        updateStatus(newStatus)
        return true
    }

    public func redeem(url: URL) async -> RedemptionResult {
        guard let redemption = url.asWebPurchaseRedemption else { return .notRedemptionURL }
        let started = generation
        let result = await Purchases.shared.redeemWebPurchase(redemption)
        switch result {
        case .success(let info):
            let redeemed = map(info)
            apply(redeemed, ifStillAt: started)
            return .redeemed(redeemed)
        case .invalidToken:
            return .failed(.invalidToken)
        case .purchaseBelongsToOtherUser:
            return .failed(.purchaseBelongsToOtherUser)
        case .expired:
            return .failed(.expired)
        case .error:
            return .failed(.providerError)
        }
    }

    public func activationCode() -> String? {
        ActivationCode.encode(appUserID: identity.appUserID())
    }

    /// Activates this installation with a code from another device. The adopted
    /// identity is persisted before access is reported, so it survives relaunch.
    public func activate(withCode code: String) async -> ActivationResult {
        guard let targetID = ActivationCode.decode(code) else { return .failed(.malformedCode) }
        guard Purchases.isConfigured else { return .failed(.providerError) }
        guard let updatingIdentity = identity as? any InstallationIdentityUpdating else {
            return .failed(.identityCannotPersist)
        }
        let previousID = identity.appUserID()
        do {
            let (info, created) = try await Purchases.shared.logIn(targetID)
            guard !created else { _ = try? await Purchases.shared.logIn(previousID); return .failed(.unknownCode) }
            let resolved = map(info)
            guard resolved.hasAccess else { _ = try? await Purchases.shared.logIn(previousID); return .failed(.noEntitlement) }
            do { try updatingIdentity.replaceAppUserID(targetID) }
            catch { _ = try? await Purchases.shared.logIn(previousID); return .failed(.identityCannotPersist) }
            publishedAppUserID = targetID
            updateStatus(resolved)
            return .activated(resolved)
        } catch { return .failed(.providerError) }
    }

    private func map(_ info: CustomerInfo) -> EntitlementStatus {
        CustomerInfoMapper(entitlementID: entitlementID, lifetimePlanIDs: lifetimePlanIDs).status(from: info)
    }

    private func updateStatus(_ newStatus: EntitlementStatus) {
        status = newStatus
        statusStore?.writeStatus(newStatus)
    }
}
