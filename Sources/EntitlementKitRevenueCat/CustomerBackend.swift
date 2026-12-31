import EntitlementKitCore
import Foundation
import RevenueCat

/// The part of the RevenueCat SDK that identity and status handling needs, so
/// those rules can be tested without configuring the SDK.
@MainActor
protocol CustomerBackend: AnyObject {
    var isConfigured: Bool { get }
    /// The SDK's current customer. Only valid once configured.
    var appUserID: String { get }
    func configure(apiKey: String, appUserID: String)
    /// Emits whenever some customer info changed. Read `cachedStatus()` for the
    /// current customer's value; the event itself may be about an earlier one.
    func changes() -> AsyncStream<Void>
    func cachedStatus() -> EntitlementStatus?
    func status(fetchingCurrent: Bool) async throws -> EntitlementStatus
    func logIn(_ appUserID: String) async throws -> EntitlementStatus
    func logOut() async throws
}

@MainActor
final class RevenueCatCustomerBackend: CustomerBackend {
    private let mapper: CustomerInfoMapper

    init(entitlementID: String, lifetimePlanIDs: Set<String>) {
        mapper = CustomerInfoMapper(entitlementID: entitlementID, lifetimePlanIDs: lifetimePlanIDs)
    }

    var isConfigured: Bool { Purchases.isConfigured }

    var appUserID: String { Purchases.shared.appUserID }

    func configure(apiKey: String, appUserID: String) {
        // An anonymous ID is the SDK's own; passing none makes it reuse it.
        if AnonymousAppUserID.matches(appUserID) {
            Purchases.configure(withAPIKey: apiKey)
        } else {
            Purchases.configure(withAPIKey: apiKey, appUserID: appUserID)
        }
    }

    func changes() -> AsyncStream<Void> {
        let infos = Purchases.shared.customerInfoStream
        return AsyncStream { continuation in
            let task = Task {
                for await _ in infos { continuation.yield() }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func cachedStatus() -> EntitlementStatus? {
        Purchases.shared.cachedCustomerInfo.map(mapper.status(from:))
    }

    func status(fetchingCurrent: Bool) async throws -> EntitlementStatus {
        let info = try await Purchases.shared.customerInfo(
            fetchPolicy: fetchingCurrent ? .fetchCurrent : .default
        )
        return mapper.status(from: info)
    }

    func logIn(_ appUserID: String) async throws -> EntitlementStatus {
        mapper.status(from: try await Purchases.shared.logIn(appUserID).customerInfo)
    }

    func logOut() async throws {
        _ = try await Purchases.shared.logOut()
    }
}

struct CustomerInfoMapper: Sendable {
    let entitlementID: String
    let lifetimePlanIDs: Set<String>

    func status(from info: CustomerInfo) -> EntitlementStatus {
        if info.nonSubscriptions.contains(where: { lifetimePlanIDs.contains($0.productIdentifier) }) {
            return .lifetime(planID: nil)
        }
        guard let entitlement = info.entitlements[entitlementID] else { return .free }
        let planID = entitlement.productIdentifier
        guard entitlement.isActive else {
            if let expiresAt = entitlement.expirationDate {
                return .expired(planID: planID, expiredAt: expiresAt)
            }
            return .free
        }
        guard let expiresAt = entitlement.expirationDate else { return .lifetime(planID: planID) }
        if entitlement.periodType == .trial { return .trial(expiresAt: expiresAt) }
        if entitlement.billingIssueDetectedAt != nil { return .grace(planID: planID, expiresAt: expiresAt) }
        return .subscribed(planID: planID, expiresAt: expiresAt, willRenew: entitlement.willRenew)
    }
}
