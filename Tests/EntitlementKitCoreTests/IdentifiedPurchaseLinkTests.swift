import EntitlementKitCore
import Foundation
import Testing

@Suite("Identified Web Purchase Links")
struct IdentifiedPurchaseLinkTests {
    private func build(_ link: String, appUserID: String) -> Result<URL, WebPurchaseLinkError> {
        WebPurchaseLinkBuilder.buildURL(
            configuration: WebBillingConfiguration(
                purchaseLink: URL(string: link)!,
                packageIDsByPlanID: ["annual": "pkg_annual"],
                callbackScheme: "rc-test"),
            planID: "annual",
            appUserID: appUserID)
    }

    @Test("the App User ID is the last path segment and package_id is kept", arguments: [
        "https://pay.rev.cat/sandbox/token/", "https://pay.rev.cat/sandbox/token",
    ])
    func path(link: String) throws {
        let url = try build(link, appUserID: "0b7e6a52-9d0f-4d6e-9d55-1c2b3a4d5e6f").get()
        #expect(url.absoluteString ==
            "https://pay.rev.cat/sandbox/token/0b7e6a52-9d0f-4d6e-9d55-1c2b3a4d5e6f?package_id=pkg_annual")
    }

    @Test("reserved characters are URL encoded")
    func encoding() throws {
        let url = try build("https://pay.rev.cat/token?email=a", appUserID: "a/b?c#d e%").get()
        #expect(url.absoluteString ==
            "https://pay.rev.cat/token/a%2Fb%3Fc%23d%20e%25?email=a&package_id=pkg_annual")
    }

    @Test("an unusable ID is rejected", arguments: ["", ".", ".."])
    func rejected(id: String) {
        #expect(build("https://pay.rev.cat/token", appUserID: id) == .failure(.invalidAppUserID))
    }
}
