//
//  CancelFlow.swift
//  Galva
//
//  Public `CancelFlow` namespace: one call that opens the Cancel Flow from
//  the app's own cancel button and returns how it ended.
//
//  The orchestration is in `SDKCore+CancelFlow.swift`; what the subscriber
//  sees is the hosted page's, in the sheet in-app messages use.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

extension Galva {

    /// The Cancel Flow: what a subscriber goes through between tapping your
    /// app's cancel button and either cancelling or deciding to stay.
    ///
    ///     let outcome = await CancelFlow.show(signInToken: token)
    ///     switch outcome {
    ///     case .stayed(let treatment): showStillSubscribed(treatment)
    ///     case .cancelled:             showCancelled()
    ///     case .handedToStore, .closed, .couldNotBeShown: break
    ///     @unknown default:            break
    ///     }
    public enum CancelFlow {

        /// How a Cancel Flow ended.
        ///
        /// Galva may add cases in minor releases. Switch with an
        /// `@unknown default` case, so a new one only warns instead of
        /// breaking your build.
        public enum Outcome: Sendable, Hashable {
            /// The subscriber accepted a treatment and keeps the
            /// subscription.
            case stayed(Treatment)
            /// Galva cancelled a web subscription.
            case cancelled
            /// The subscriber was sent to the App Store's cancel step. Galva
            /// doesn't know yet whether they cancelled there.
            case handedToStore
            /// The subscriber closed the sheet without deciding. No
            /// subscription changed.
            case closed
            /// The sheet couldn't be shown. Galva opened the App Store's
            /// subscription page, or your app's hosted page for a web
            /// subscription, so the subscriber can still cancel.
            case couldNotBeShown
        }

        /// What the subscriber accepted instead of cancelling.
        ///
        /// Galva adds treatments over time. One this SDK version doesn't
        /// know still arrives, carrying the server's raw value, so switch
        /// with a `default` case. A struct rather than an enum, so adding a
        /// treatment never breaks your build.
        public struct Treatment: RawRepresentable, Sendable, Hashable, CustomStringConvertible {

            /// The server's identifier for the treatment, e.g. `"pause"`.
            public let rawValue: String

            public init(rawValue: String) {
                self.rawValue = rawValue
            }

            /// Billing stops for a while.
            public static let pause = Treatment(rawValue: "pause")
            /// A lower price.
            public static let discount = Treatment(rawValue: "discount")
            /// A different plan.
            public static let switchPlan = Treatment(rawValue: "switch-plan")
            /// A reminder before the next renewal.
            public static let reminder = Treatment(rawValue: "reminder")
            /// A message about what the subscriber keeps by staying.
            public static let message = Treatment(rawValue: "message")

            public var description: String { rawValue }
        }

        #if canImport(UIKit) && canImport(WebKit)
        /// Open the Cancel Flow as a sheet on the topmost view controller in
        /// `scene`, and return how it ended once the sheet closes.
        ///
        /// It never throws: when the sheet can't be shown — no network, an
        /// error, `Galva.configure` hasn't run — Galva opens the page where
        /// the subscriber can cancel and returns `.couldNotBeShown`.
        ///
        /// While a Cancel Flow is open, another call doesn't open a second
        /// one. It returns the open one's outcome.
        ///
        /// - Parameters:
        ///   - scene: The window scene to present in. Default: your app's
        ///     active window scene.
        ///   - product: The Galva product the subscriber wants to cancel.
        ///     Without it, the sheet asks which subscription when there are
        ///     several.
        ///   - signInToken: Your app's sign-in token for the subscriber, from
        ///     the sign-in system connected in Galva. Galva needs proof of who
        ///     the subscriber is before it shows or changes a web
        ///     subscription; a user ID isn't proof. App Store subscriptions
        ///     don't need it. The SDK sends the token to Galva and doesn't
        ///     store or log it.
        public static func show(
            in scene: UIWindowScene? = nil,
            product: String? = nil,
            signInToken: String? = nil
        ) async -> Outcome {
            await SDKCore.shared.showCancelFlow(in: scene, product: product, signInToken: signInToken)
        }
        #endif
    }
}
