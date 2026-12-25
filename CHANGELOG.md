# Changelog

All notable changes to the Galva iOS SDK are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the SDK follows [Semantic Versioning](https://semver.org/).

Minor releases may add values to `InAppMessages.WorkflowType` and `Galva.LogCategory`, and cases to `InAppMessages.Error`, `Galva.PurchaseError` and `CancelFlow.Outcome`. Switch on those with a `default` or `@unknown default` case.

## [Unreleased]

### Added

- **Cancel Flow:** `CancelFlow.show(in:product:signInToken:)` opens the Cancel Flow from your app's own cancel button and returns a `CancelFlow.Outcome` when its sheet closes: `.stayed` with the treatment the subscriber accepted, `.cancelled`, `.handedToStore`, `.closed` or `.couldNotBeShown`. When the sheet can't be shown, the SDK opens the App Store's subscription page, or your app's hosted page for a web subscription, so cancelling is never blocked. `CancelFlow` is declared under `Galva`, like `AppUser`: an app with its own type of that name writes `Galva.CancelFlow`.

## [1.0.0] - 2026-10-27

First public release.

### Added

- **Setup:** `Galva.configure(apiKey:)`, with production, development and custom environments, log levels, log categories (including `.inAppMessages` and `.purchases`) for Console.app filtering, custom loggers (`GalvaLogger`), and automatic `session_start` and Apple Search Ads attribution.
- **Subscribers:** `AppUser.identify(userId:appAccountToken:)`, `AppUser.logOut()`, built-in and custom attributes with `AppUser.set`, and synchronous `AppUser.identifiedUserId` and `AppUser.appAccountToken`. `AppUser`, `AppEvents` and `InAppMessages` are declared under `Galva`, with the top-level names as shorthands, so an app with its own type of one of those names writes `Galva.AppUser`, `Galva.AppEvents` or `Galva.InAppMessages`.
- **Events:** `AppEvents.track`, including typed events. Calls are saved to disk and uploaded in batches, with retry and backoff.
- **In-app messages:** Galva presents each message automatically, as a sheet on the app's active window. With `inAppMessages: .manual`, your app reads `InAppMessages.messages` and presents them itself, with `.inAppMessageSheet(_:)` in SwiftUI or `message.show()` in UIKit, which throws an `InAppMessages.Error` when a message can't be shown. A message that arrives before the app starts reading is held for it, and one that can't be shown for a reason that may clear up, such as no network, can be delivered again the next time the app becomes active. `InAppMessages.checkForMessages()` checks on demand. Offers in messages are bought with StoreKit, with Galva-signed promotional offers and the subscriber's app account token. Without an In-App Purchase key in Galva, a promotional offer arrives unsigned, and the SDK's StoreKit purchase fails with `invalidOffer`. `InAppMessages.WorkflowType` carries any workflow type, including ones Galva adds after this release.
- **Deep links:** your app's `gv-` URL scheme opens Galva's messages and offers. SwiftUI apps forward links with `.onOpenURL { url in Galva.handleOpenURL(url) }`; UIKit apps forward them from their app and scene delegates.
- **Push:** device token registration with `Galva.application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`, and tap and dismiss tracking for Galva's notifications with `Galva.userNotificationCenter(_:didReceive:)`.
- **Purchases:** `Galva.reconcileTransactions()` and an automatic StoreKit transaction sweep match purchases to subscribers.
- **Purchase controllers:** `GalvaPurchaseController` and `Galva.setPurchaseController(_:)` run offer purchases through your own billing code. A controller also receives promotional offers Galva couldn't sign (`Galva.PromotionalOffer.compactJWS` is `nil`), for a billing SDK that can sign them itself.
- **Integrations:** `Galva.configure(…, integrations:)` connects packages such as [GalvaRevenueCat](https://github.com/Galva-io/galva-ios-revenuecat).
- **Privacy:** a privacy manifest (`PrivacyInfo.xcprivacy`) that declares the data the SDK collects and its two required-reason APIs, `UserDefaults` and system boot time. `Galva.setOptOut(_:)` stops the SDK's analytics and attribution, including the in-app message page's, while messages keep working. The SDK doesn't send the device's name, and its logs leave out the query strings of the URLs it requests.

[1.0.0]: https://github.com/Galva-io/galva-ios/releases/tag/v1.0.0
