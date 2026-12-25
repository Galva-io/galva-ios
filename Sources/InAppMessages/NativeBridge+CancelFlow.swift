//
//  NativeBridge+CancelFlow.swift
//  Galva
//
//  The bridge methods only a Cancel Flow page has. A message's page gets
//  `unknownMethod` for them: it's served against bridge protocol 1.0, which
//  doesn't include them.
//
//  Surface:
//    • `handleSetOutcome(payload:)` — record how the flow ended
//    • `handleShowManageSubscriptions()` — the App Store's in-app
//       subscription sheet
//

import Foundation
import StoreKit
#if canImport(WebKit)
import WebKit
#endif
#if canImport(UIKit)
import UIKit
#endif

#if canImport(WebKit) && canImport(UIKit)

extension NativeBridge {

    /// The bridge contract version this page is served against.
    var bridgeProtocol: String {
        cancelFlow == nil ? SDKConstants.bridgeProtocolVersion : SDKConstants.cancelFlowBridgeProtocolVersion
    }

    /// Record the outcome `CancelFlow.show` returns when the sheet closes.
    /// The page calls it as soon as the outcome is known; the last one wins.
    func handleSetOutcome(payload: [String: AnyJSONValue]?) -> Result<AnyJSONValue?, BridgeError> {
        guard let cancelFlow else { return .failure(Self.cancelFlowOnly(.setOutcome)) }
        guard let outcome = CancelFlow.Outcome(bridgePayload: payload) else {
            return .failure(BridgeError(
                code: .invalidPayload,
                message: "setOutcome requires a known outcome, and a treatment with \"stayed\""
            ))
        }
        cancelFlow.report(outcome)
        return .success(nil)
    }

    /// Present the App Store's subscription sheet over the flow, and answer
    /// once it closes. It doesn't say whether the subscriber cancelled. On a
    /// failure the page can still use `openManageSubscription`.
    func handleShowManageSubscriptions() async -> Result<AnyJSONValue?, BridgeError> {
        guard cancelFlow != nil else { return .failure(Self.cancelFlowOnly(.showManageSubscriptions)) }
        guard let scene = host?.webView?.window?.windowScene else {
            return .failure(BridgeError(
                code: .noActiveMessage,
                message: "The sheet isn't on screen"
            ))
        }
        do {
            try await AppStore.showManageSubscriptions(in: scene)
            return .success(nil)
        } catch {
            logger.warning(.inAppMessages, "bridge showManageSubscriptions failed", error: error)
            return .failure(BridgeError(
                code: .urlOpenFailed,
                message: "The subscription sheet could not be opened"
            ))
        }
    }

    private static func cancelFlowOnly(_ method: BridgeMethod) -> BridgeError {
        BridgeError(code: .unknownMethod, message: "\(method.rawValue) is available in a Cancel Flow only")
    }
}

#endif // canImport(WebKit) && canImport(UIKit)
