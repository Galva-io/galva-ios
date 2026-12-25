//
//  CancelFlowWireModels.swift
//  Galva
//
//  INTERNAL wire format of the Cancel Flow. Two contracts, both kept in this
//  file so a change on the server or in the page touches one place:
//
//      • POST /v1/portal/sessions   opens the session the sheet shows
//      • galva.setOutcome(…)        the page reporting how the flow ended
//
//  The session API is shared with the Customer Portal and Refund Flow
//  (`entryFlow` tells them apart).
//

import Foundation

// MARK: - Session request

struct CancelFlowSessionRequest: Sendable, Codable, Hashable {
    /// Which flow the session opens on.
    let entryFlow: String
    /// The Galva product to cancel. The page asks when it's missing and
    /// there are several subscriptions.
    let product: String?
    /// The app's proof of who the subscriber is. The ids below never
    /// authorize showing or changing a web subscription.
    let signInToken: String?
    let anonymousId: String
    let endUserId: String?
    let devicePlatform: ResolveRequest.DevicePlatform
    /// The session is shown inside an app, so the server applies the Store
    /// Rules Guard — also to the hosted page it returns as a fallback.
    let inApp: Bool
    /// App Store storefront (ISO 3166-1 alpha-3), which the guard's rules
    /// depend on. Missing when StoreKit can't tell: the server then allows
    /// no guarded action.
    let storefrontCountryCode: String?
    let locale: String
    /// The server pins a page that works with this bridge version.
    let bridgeProtocolVersion: String

    init(
        product: String?,
        signInToken: String?,
        anonymousId: String,
        endUserId: String?,
        storefrontCountryCode: String?,
        locale: String
    ) {
        self.entryFlow = "cancel"
        self.product = product.nonEmpty
        self.signInToken = signInToken.nonEmpty
        self.anonymousId = anonymousId
        self.endUserId = endUserId
        self.devicePlatform = .ios
        self.inApp = true
        self.storefrontCountryCode = storefrontCountryCode
        self.locale = locale
        self.bridgeProtocolVersion = SDKConstants.cancelFlowBridgeProtocolVersion
    }
}

private extension Optional where Wrapped == String {
    /// `nil` for an empty string, which an app may pass for "none".
    var nonEmpty: String? {
        flatMap { $0.isEmpty ? nil : $0 }
    }
}

// MARK: - Session response

struct CancelFlowSessionResponse: Sendable, Decodable {
    let data: CancelFlowSession
}

struct CancelFlowSession: Sendable, Decodable {
    let sessionId: String
    /// Authorizes the page's own calls for this session. Handed to the page
    /// through `getPageContext`; never logged.
    let sessionToken: String
    /// The page to load. Required, unlike a message's: a page the server
    /// didn't pick for this session may not know the Cancel Flow.
    let webviewVersion: String
    /// What the page renders. Opaque to the SDK, as a message's payload is.
    let payload: Payload
    /// The same flow on the web, for a web subscription. Missing when the
    /// subscription is the store's: then the store's page is the fallback.
    let hostedUrl: String?
}

// MARK: - setOutcome payload

extension CancelFlow.Outcome {
    /// Read `galva.setOutcome(…)`'s payload:
    ///
    ///     { "outcome": "stayed", "treatment": "pause" }
    ///     { "outcome": "cancelled" | "handedToStore" | "closed" }
    ///
    /// `nil` for anything else. `couldNotBeShown` is the SDK's to report,
    /// not the page's.
    init?(bridgePayload payload: [String: AnyJSONValue]?) {
        guard case .string(let name)? = payload?["outcome"] else { return nil }
        switch name {
        case "stayed":
            guard case .string(let treatment)? = payload?["treatment"], !treatment.isEmpty else { return nil }
            self = .stayed(.init(rawValue: treatment))
        case "cancelled":
            self = .cancelled
        case "handedToStore":
            self = .handedToStore
        case "closed":
            self = .closed
        default:
            return nil
        }
    }
}
