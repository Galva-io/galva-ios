//
//  SDKCore+CancelFlow.swift
//  Galva
//
//  `CancelFlow.show(…)`:
//      1. open a session with Galva          POST /v1/portal/sessions
//      2. get the page the session pins      WebViewBundleCache
//      3. present it, in the in-app message sheet, and wait for it to close
//      4. if any of that fails, open the page where the subscriber can
//         cancel (`CancelFlowFallback`)
//
//  In-app messages stay away while it runs: it holds the display slot, so a
//  poll can't deliver a message that would replace the sheet.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

#if canImport(UIKit) && canImport(WebKit)

extension SDKCore {

    /// Show the Cancel Flow and return how it ended. A call made while one
    /// is open gets that one's outcome.
    func showCancelFlow(
        in scene: UIWindowScene?,
        product: String?,
        signInToken: String?
    ) async -> CancelFlow.Outcome {
        if let cancelFlowTask {
            logger.debug(.inAppMessages, "cancel flow already open — returning its outcome")
            return await cancelFlowTask.value
        }
        // Can't start before the assignment: the task runs on this actor.
        let task = Task { () -> CancelFlow.Outcome in
            defer { self.cancelFlowTask = nil }
            return await self.runCancelFlow(in: scene, product: product, signInToken: signInToken)
        }
        cancelFlowTask = task
        return await task.value
    }

    private func runCancelFlow(
        in scene: UIWindowScene?,
        product: String?,
        signInToken: String?
    ) async -> CancelFlow.Outcome {
        guard configured, let manager = inAppMessageManager, let bundleCache else {
            logger.warning(.inAppMessages, "cancel flow not shown — call Galva.configure first")
            await openCancelFlowFallback(session: nil)
            return .couldNotBeShown
        }

        let claim = UUID().uuidString
        manager.claimDisplaySlot(messageId: claim)
        var session: CancelFlowSession?
        var outcome: CancelFlow.Outcome
        do {
            let opened = try await withTimeLimit(cancelFlowPrepareTimeout) {
                try await manager.openCancelFlowSession(product: product, signInToken: signInToken)
            }
            session = opened
            let bundleURL = try await withTimeLimit(cancelFlowPrepareTimeout) {
                try await bundleCache.bundleURL(for: opened.webviewVersion)
            }
            guard let presenter = await inAppMessagePresenter() else {
                throw InAppMessages.Error.notConfigured
            }
            outcome = try await presenter.showCancelFlow(
                opened,
                bundleURL: bundleURL,
                in: scene,
                prefetchedProducts: storeKitPrefetcher?.currentSummaryObject() ?? [:]
            )
        } catch {
            logger.warning(.inAppMessages, "cancel flow not shown", error: error)
            outcome = .couldNotBeShown
        }
        // No-op once the sheet was on screen: it spent the slot.
        manager.releaseDisplaySlot(messageId: claim)
        if outcome == .couldNotBeShown {
            await openCancelFlowFallback(session: session)
        }
        return outcome
    }

    private func openCancelFlowFallback(session: CancelFlowSession?) async {
        // The device's subscriptions only matter when Galva didn't say.
        // StoreKit can be slow to answer, and the subscriber is waiting.
        let environment = cancelFlowEnvironment
        let manager = inAppMessageManager
        var hasStoreSubscription = false
        var storefront: String?
        if session == nil {
            hasStoreSubscription = (try? await withTimeLimit(2) { await environment.hasStoreSubscription() }) ?? false
            if !hasStoreSubscription {
                storefront = (try? await withTimeLimit(2) { await manager?.currentStorefrontTerritory() }) ?? nil
            }
        }
        let url = CancelFlowFallback.url(
            session: session,
            hasStoreSubscription: hasStoreSubscription,
            hostedPortalURL: initializationManager?.current?.hostedPortalUrl,
            storefrontCountryCode: storefront
        )
        logger.info(.inAppMessages, "cancel flow fallback opened", metadata: ["url": url.loggableLocation])
        await environment.openURL(url)
    }
}

// MARK: - Time limit

struct TimeLimitExceeded: Error {}

/// Run `operation`, giving up after `seconds`. The subscriber tapped a button
/// and sees nothing until the sheet opens, so preparing it can't take as long
/// as the requests themselves may. Returns at the limit even when `operation`
/// ignores cancellation, as StoreKit's calls can.
func withTimeLimit<Value: Sendable>(
    _ seconds: TimeInterval,
    _ operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let race = Race<Value>()
    let work = Task {
        do { race.finish(.success(try await operation())) } catch { race.finish(.failure(error)) }
    }
    let timer = Task {
        do { try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)) } catch { return }
        race.finish(.failure(TimeLimitExceeded()))
    }
    defer {
        work.cancel()
        timer.cancel()
    }
    return try await withCheckedThrowingContinuation { race.wait($0) }
}

/// Hands the first result to one waiter, whichever of the two comes first.
private final class Race<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, any Error>?
    private var continuation: CheckedContinuation<Value, any Error>?

    func finish(_ result: Result<Value, any Error>) {
        lock.lock()
        guard self.result == nil else { return lock.unlock() }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    func wait(_ continuation: CheckedContinuation<Value, any Error>) {
        lock.lock()
        guard let result else {
            self.continuation = continuation
            return lock.unlock()
        }
        lock.unlock()
        continuation.resume(with: result)
    }
}

#endif
