//
//  CancelFlowFallback.swift
//  Galva
//
//  Where the subscriber goes when the Cancel Flow sheet can't be shown, so
//  cancelling is never blocked:
//      • App Store subscription → the App Store's subscription page
//      • web subscription       → the hosted page, in the browser
//

import Foundation
import StoreKit
#if canImport(UIKit)
import UIKit
#endif

enum CancelFlowFallback {

    /// The App Store's manage-subscriptions page.
    static let storeURL = URL(string: "https://apps.apple.com/account/subscriptions")! // galva-lint:disable reason="build-time literal"

    /// The page to open.
    ///
    /// With a `session`, the server already said which kind of subscription
    /// this is. Without one, the device has to tell: an App Store
    /// subscription on it goes to the store, otherwise to the app's hosted
    /// portal. The store's page is the last resort.
    static func url(
        session: CancelFlowSession?,
        hasStoreSubscription: Bool,
        hostedPortalURL: String?,
        storefrontCountryCode: String?
    ) -> URL {
        if let session {
            return webURL(session.hostedUrl) ?? storeURL
        }
        if hasStoreSubscription { return storeURL }
        guard let portal = webURL(hostedPortalURL),
              var components = URLComponents(url: portal, resolvingAgainstBaseURL: false) else {
            return storeURL
        }
        // Say the page is opened from inside an app, and in which
        // storefront, so it applies the Store Rules Guard.
        var query = components.queryItems ?? []
        query.append(URLQueryItem(name: "inApp", value: "true"))
        if let storefrontCountryCode {
            query.append(URLQueryItem(name: "storefront", value: storefrontCountryCode))
        }
        components.queryItems = query
        return components.url ?? storeURL
    }

    /// `string` as a URL to open in the browser: https only.
    private static func webURL(_ string: String?) -> URL? {
        guard let string, let url = URL(string: string),
              url.scheme?.lowercased() == "https", url.host != nil else { return nil }
        return url
    }
}

/// What the Cancel Flow asks of the system outside its sheet. Injectable so
/// tests neither open a page nor wait on StoreKit.
struct CancelFlowEnvironment: Sendable {
    /// Open a page outside the app.
    var openURL: @MainActor @Sendable (URL) async -> Void
    /// Whether this device's App Store account has an auto-renewable
    /// subscription of this app.
    var hasStoreSubscription: @Sendable () async -> Bool

    static let live = CancelFlowEnvironment(
        openURL: { url in
            #if canImport(UIKit)
            await UIApplication.shared.open(url)
            #endif
        },
        hasStoreSubscription: {
            for await entitlement in Transaction.currentEntitlements {
                if case .verified(let transaction) = entitlement, transaction.productType == .autoRenewable {
                    return true
                }
            }
            return false
        }
    )
}
