//
//  SDKCore.swift
//  Galva
//
//  Internal singleton that owns all SDK state. The public API in Galva.swift
//  is a thin layer that hops onto `GalvaActor` and calls methods here.
//
//  ┌────────────────────────────────────────────────────────────────────────┐
//  │  Threading                                                              │
//  │  • Every mutable property is GalvaActor-isolated.                       │
//  │  • `cachedEndUserId` mirrors the identified user id in a lock so the    │
//  │    public synchronous getter `AppUser.identifiedUserId` can read it     │
//  │    from any thread without awaiting.                                    │
//  │  • The startup gate (`submit`) is lock-protected too, so public calls   │
//  │    can be held synchronously while configure() runs.                    │
//  │                                                                         │
//  │  Lifecycle                                                              │
//  │  • configure() — captures the UI snapshot on MainActor, wires up        │
//  │                  IdentityStore + Uploader + MessageQueue. Public calls  │
//  │                  made meanwhile wait, then run in call order.           │
//  │  • identify/track/logOut — enqueue a Message; queue does the rest.      │
//  │                                                                         │
//  │  All emits go through MessageQueue → UploadConsumer → Uploader → HTTP.  │
//  └────────────────────────────────────────────────────────────────────────┘
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(WebKit)
import WebKit
#endif
import StoreKit

@GalvaActor
final class SDKCore {

    /// The SDK every public entry point talks to. A test can put its own core
    /// in its place with `SDKCoreTestBinding` — never bound in production.
    nonisolated static var shared: SDKCore { SDKCoreTestBinding.core ?? instance }
    nonisolated private static let instance = SDKCore()

    /// `nonisolated` + internal so tests can construct fresh instances
    /// (the production singleton would otherwise accumulate state across
    /// tests). Production callers use `.shared`.
    nonisolated init() {}

    // MARK: State
    //
    // A few members below are deliberately `internal` rather than `private`
    // so that the test target's `configureForTesting` (reached through
    // `@testable import`) can wire pre-built dependencies in without going
    // through the production `configure(apiKey:...)` path.

    var configured = false
    private var logLevel: Galva.LogLevel = .warning
    /// How in-app messages reach the screen — `configure(…, inAppMessages:)`.
    private var inAppMessagePresentation: InAppMessages.Presentation = .automatic

    var identity: IdentityStore?
    var queue: MessageQueue?
    var contextProvider: ContextProvider?

    /// SDK initialization: caches the /sdk/initialize response and exposes
    /// the resolved data (webview versions, batch config, products) to the
    /// in-app message pipeline.
    var initializationManager: InitializationManager?

    /// In-app message manager — polling, payload resolution, stream
    /// fan-out. `nil` before configure() lands.
    var inAppMessageManager: InAppMessageManager?

    /// Guaranteed-delivery queue for `shouldRetry` apiFetch requests from
    /// the in-app message bundle. `nil` before configure() lands. Drained on
    /// configure (flush survivors) and every foreground.
    var durableRequestQueue: DurableRequestQueue?

    /// In-app messages shown without the server learning so — while opted
    /// out — kept across launches so polls don't deliver them again. `nil`
    /// before configure() lands.
    var presentedMessageLog: PresentedMessageLog?

    /// Broadcast hub for the `InAppMessages.messages` AsyncStream. Held
    /// here because `InAppMessages.messages` (a `static var`) needs a
    /// stable per-SDK reference across calls.
    let inAppMessageStream = InAppMessageStream()

    /// On-disk cache for WebView HTML bundles.
    var bundleCache: WebViewBundleCache?

    /// StoreKit warm-cache for product metadata referenced by in-app
    /// message offers. Populated after each successful /sdk/initialize
    /// refresh; the WebView presenter injects its current snapshot as
    /// `window.galvaProducts` on every present.
    var storeKitPrefetcher: StoreKitProductPrefetcher?

    /// `Transaction.all` sweeper that posts
    /// `(originalTransactionId, userId)` mappings to Galva so organic
    /// purchases (native paywall, restored, family-shared) can be joined
    /// to the right user even when no `appAccountToken` made it onto the
    /// App Store receipt. See
    /// https://docs.galva.io/integrations/app-store#match-purchases-to-subscribers
    var transactionObserver: StoreKitTransactionObserver?

    /// Foreground lifecycle observer driving the in-app message poller.
    /// Held to keep the registration alive across the SDK's lifetime.
    /// `nonisolated(unsafe)` because `AppLifecycleObserver` is `@MainActor`
    /// and we only ever assign / read it through GalvaActor code paths —
    /// the box is never mutated concurrently.
    nonisolated(unsafe) var lifecycleObserver: AppLifecycleObserver?

    /// Presents published in-app messages in `.automatic` mode; `nil` in
    /// `.manual` mode. `@MainActor`; held the same way as
    /// `lifecycleObserver` for the SDK's lifetime.
    nonisolated(unsafe) var messageDelivery: InAppMessageDelivery?

    /// Session tracker (auto-emits `session_start`). Created only when
    /// `autoTrackCategories` includes `.lifecycle` — `nil` otherwise so
    /// the foreground callback skips the dispatch entirely.
    var sessionTracker: SessionTracker?

    #if canImport(UIKit) && canImport(WebKit)
    /// WebView overlay presenter. Created lazily on first show(in:).
    /// `nonisolated(unsafe)` for the same reason as the lifecycle observer:
    /// `@MainActor`-isolated but stored from `@GalvaActor` configure().
    nonisolated(unsafe) var presenter: InAppMessagePresenter?

    /// The Cancel Flow being shown, from `CancelFlow.show` until its sheet
    /// closes and any fallback has opened. See `SDKCore+CancelFlow.swift`.
    var cancelFlowTask: Task<CancelFlow.Outcome, Never>?
    #endif

    /// What the Cancel Flow asks of the system. Replaced in tests.
    var cancelFlowEnvironment = CancelFlowEnvironment.live

    /// How long each step before the Cancel Flow's sheet may take: opening
    /// the session, then getting its page. Past it, the fallback runs.
    var cancelFlowPrepareTimeout: TimeInterval = 10

    /// The configured "sink" — user-supplied or the default OSLog logger.
    /// Stored separately from `logger` because we need to re-wrap it in a
    /// `LevelFilterLogger` whenever the level OR the sink changes.
    private var sinkLogger: any GalvaLogger = OSLogLogger()

    /// Logger used by every SDK call site and handed to every subsystem and
    /// integration. Forwards to a `LevelFilterLogger` wrapping `sinkLogger`,
    /// swapped in by `rebuildLogger()`, so loggers handed out at configure
    /// follow later level and sink changes. `nonisolated` so synchronous
    /// entry points can log.
    nonisolated let logger = LiveLogger(LevelFilterLogger(
        minLevel: .warning,
        wrapped: OSLogLogger()
    ))

    /// Thread-safe mirror of the identified endUserId. Mutated whenever
    /// identify/logOut runs on GalvaActor; read by `AppUser.identifiedUserId`
    /// from any context without awaiting. The lock itself is nonisolated so
    /// the read path doesn't need to hop onto GalvaActor.
    nonisolated private static let _identifiedUserIdLock = NSLock()
    nonisolated(unsafe) private static var _identifiedUserId: String?

    /// Thread-safe mirror of the *resolved* StoreKit `appAccountToken` — the
    /// developer override from `identify(userId:appAccountToken:)` when set,
    /// otherwise the token Galva generates and attaches to its own purchases
    /// (the `anonymousId` rendered as a UUID). This is the exact value
    /// `IdentityStore.purchaseAttributionToken` hands to StoreKit, mirrored here
    /// so `AppUser.appAccountToken` can read it sync from any thread. Refreshed
    /// whenever configure/identify/logOut runs on GalvaActor; `nil` only before
    /// `configure()`.
    nonisolated private static let _appAccountTokenLock = NSLock()
    nonisolated(unsafe) private static var _appAccountToken: UUID?

    // MARK: Opt-out
    //
    // Persisted "do not track" flag with a lock-protected mirror so the
    // public `Galva.isOptedOut` accessor can read sync from any thread.
    // Loaded at configure(); `Galva.setOptOut` sets it on the caller's
    // thread, so it holds for every call made after it — configure's own
    // work included.
    //
    // When opted out the SDK:
    //   • drops every `track` / `identify` / `createEndpoint` call silently
    //   • skips the auto-tracked `session_start` emission
    //   • skips `Transaction.all` sweeps
    //   • purges the persisted event queue on the false → true transition,
    //     and at configure (for an opt-out made before the queue existed)
    //   • doesn't send or queue the in-app page's analytics (every
    //     `POST /communications/track` but `offer_completed`) — the bridge
    //     answers them itself — and purges the ones still in the durable
    //     apiFetch queue on the transition and before every drain
    //   • remembers on the device the messages it shows, which the withheld
    //     `offer_viewed` / `survey_viewed` would have marked presented on the
    //     server, so later launches' polls don't deliver them again
    // In-app message polling + rendering keep working; opt-out blocks
    // telemetry, not user-visible feature delivery. So these still go to
    // Galva: the foreground poll and resolve (anonymousId, endUserId,
    // storefront), bundle downloads, the page's requests for what the user
    // does (survey answers, follow-up text, offer acceptance, the completed
    // offer purchase's `offer_completed`) and the `appAccountToken` on
    // purchases Galva starts.

    nonisolated private static let _optedOutLock = NSLock()
    /// `nil` until loaded at configure() or set.
    nonisolated(unsafe) private static var _optedOut: Bool?
    /// `nonisolated` so the static load / set helpers (called from non-
    /// GalvaActor contexts during configure() bootstrap) can reach it.
    nonisolated static let optedOutDefaultsKey = "co.galva.optedOut"

    /// Lock-protected sync read of the persisted opt-out flag.
    nonisolated var isOptedOut: Bool {
        Self._optedOutLock.lock()
        defer { Self._optedOutLock.unlock() }
        return Self._optedOut ?? false
    }

    /// Set the cached + persisted opt-out flag. Returns `true` if the
    /// value actually changed (callers use this to decide whether to
    /// purge the queue / log).
    @discardableResult
    nonisolated static func setOptedOutFlag(
        _ value: Bool,
        defaults: UserDefaults = .standard
    ) -> Bool {
        _optedOutLock.lock()
        let changed = (_optedOut ?? false) != value
        _optedOut = value
        _optedOutLock.unlock()
        defaults.set(value, forKey: optedOutDefaultsKey)
        return changed
    }

    /// Load the persisted opt-out flag into the in-memory mirror. Called
    /// once at `configure()`. A flag `Galva.setOptOut` set before then wins
    /// — it may not have reached `defaults` yet.
    nonisolated static func loadOptedOutFlag(defaults: UserDefaults = .standard) {
        _optedOutLock.lock()
        defer { _optedOutLock.unlock() }
        guard _optedOut == nil else { return }
        _optedOut = defaults.bool(forKey: optedOutDefaultsKey)
    }

    /// `Galva.setOptOut(_:)`: set the flag now, then purge the queue once the
    /// SDK takes calls.
    nonisolated func requestOptOut(_ value: Bool, defaults: UserDefaults = .standard) {
        guard Self.setOptedOutFlag(value, defaults: defaults) else { return }
        submit { await $0.optOutDidChange(to: value) }
    }

    /// Purge the queues on the false → true transition so pre-existing
    /// events don't leak after the user opts out. Internal so the tests'
    /// `setOptedOut` can await it.
    func optOutDidChange(to value: Bool) async {
        if value {
            // Drop everything still on disk so opting back in doesn't
            // resurrect events the user wanted ignored.
            try? await queue?.clearQueue()
            await purgeQueuedPageAnalytics()
            logger.info(.configuration, "opted out — queued events purged")
        } else {
            logger.info(.configuration, "opted back in")
        }
    }

    nonisolated var cachedEndUserId: String? {
        Self._identifiedUserIdLock.lock()
        defer { Self._identifiedUserIdLock.unlock() }
        return Self._identifiedUserId
    }

    func setCachedEndUserId(_ value: String?) {
        Self._identifiedUserIdLock.lock()
        Self._identifiedUserId = value
        Self._identifiedUserIdLock.unlock()
    }

    /// Lock-protected sync read of the resolved purchase `appAccountToken`
    /// (developer override or Galva's generated token). `nil` only before
    /// `configure()`. Mirror of `cachedEndUserId`.
    nonisolated var cachedAppAccountToken: UUID? {
        Self._appAccountTokenLock.lock()
        defer { Self._appAccountTokenLock.unlock() }
        return Self._appAccountToken
    }

    func setCachedAppAccountToken(_ value: UUID?) {
        Self._appAccountTokenLock.lock()
        Self._appAccountToken = value
        Self._appAccountTokenLock.unlock()
    }

    // MARK: Startup gate
    //
    // `Galva.configure` returns before `configure()` runs, and `configure()`
    // suspends (MainActor snapshot, seed identify) before the SDK can take
    // calls. Public entry points go through `submit(_:)`, which holds their
    // work while a configure is pending and starts it, in call order, once
    // configure can take it — before the queue uploads what a previous
    // launch left. Calls made before any configure run straight away and
    // drop with a warning, as before.

    private enum ConfigurePhase {
        /// No configure requested yet.
        case idle
        /// `Galva.configure` claimed configuration; `configure()` hasn't started.
        case claimed
        /// `configure()` is running.
        case running
        /// `configure()` takes calls (its queue may still be starting).
        case finished
    }

    nonisolated private let phaseLock = NSLock()
    nonisolated(unsafe) private var phase: ConfigurePhase = .idle
    /// Work submitted while configure is pending, in call order.
    nonisolated(unsafe) private var heldWork: [@Sendable @GalvaActor (SDKCore) async -> Void] = []

    /// Claim configuration for `Galva.configure`, synchronously, so a repeat
    /// call is refused before either reaches GalvaActor. Logs and returns
    /// `false` when configuration was already claimed.
    nonisolated func claimConfiguration() -> Bool {
        phaseLock.lock()
        let claimed = phase == .idle
        if claimed { phase = .claimed }
        phaseLock.unlock()
        if !claimed {
            logger.warning(.configuration, "configure called more than once — ignoring")
        }
        return claimed
    }

    /// Mark `configure()` as running. Called before its first await, so a
    /// second configure that lands while it's suspended is refused.
    func beginConfiguring() -> Bool {
        phaseLock.lock()
        defer { phaseLock.unlock() }
        guard phase == .idle || phase == .claimed else { return false }
        phase = .running
        return true
    }

    /// Start the work held while configuring, in call order, and stop holding.
    private func openStartupGate() {
        phaseLock.lock()
        defer { phaseLock.unlock() }
        phase = .finished
        for work in heldWork {
            Task { @GalvaActor in await work(self) }
        }
        heldWork.removeAll()
    }

    /// Run `work` on GalvaActor — the path every public entry point takes.
    /// Held while a configure is pending; otherwise started now. Tasks are
    /// created under the lock, so a new call can't overtake held ones.
    nonisolated func submit(_ work: @escaping @Sendable @GalvaActor (SDKCore) async -> Void) {
        phaseLock.lock()
        defer { phaseLock.unlock() }
        switch phase {
        case .claimed, .running:
            heldWork.append(work)
        case .idle, .finished:
            Task { @GalvaActor in await work(self) }
        }
    }

    // MARK: Configure

    func configure(
        apiKey: String,
        environment: Galva.Environment,
        autoTrack: Galva.AutoTrackCategory,
        logLevel: Galva.LogLevel,
        userLogger: (any GalvaLogger)?,
        inAppMessages: InAppMessages.Presentation,
        integrations: [Galva.Integration]
    ) async {
        guard beginConfiguring() else {
            logger.warning(.configuration, "configure called more than once — ignoring")
            return
        }

        self.inAppMessagePresentation = inAppMessages
        self.logLevel = logLevel
        if let userLogger {
            self.sinkLogger = userLogger
        }
        rebuildLogger()

        // Load persisted opt-out flag into the in-memory mirror so the
        // public `Galva.isOptedOut` accessor returns the right value
        // from any thread before the next mutation.
        Self.loadOptedOutFlag()

        let identity = IdentityStore()
        self.identity = identity

        // Capture UI-bound system properties once on MainActor.
        let snapshot = await MainActor.run { DeviceSnapshot.capture() }
        // Seed the context with any device push token persisted from a previous
        // launch so `context.device.token` is populated from the first message.
        let contextProvider = ContextProvider(deviceToken: identity.deviceToken, snapshot: snapshot)
        self.contextProvider = contextProvider
        setCachedEndUserId(identity.endUserId)
        // Seed the resolved purchase token so `AppUser.appAccountToken` returns
        // the generated token (anonymousId-as-UUID) even before any identify().
        setCachedAppAccountToken(identity.purchaseAttributionToken)

        let uploader = Uploader(
            baseURL: environment.apiBaseURL,
            apiKey: apiKey,
            session: .shared,
            logger: logger
        )

        let consumer = UploadConsumer(uploader: uploader, logger: logger)
        let queue = MessageQueue(
            consumer: consumer,
            options: .init(
                batchingWindow: .init(
                    timeWindow: SDKConstants.defaultFlushInterval,
                    maxCount: SDKConstants.defaultFlushAtCount
                ),
                maxStoredCount: SDKConstants.defaultMaxStoredMessages
            ),
            name: "default",
            logger: logger
        )
        self.queue = queue

        // Build the in-app messaging stack. Failures here log + skip — we
        // never block configure() on optional features.
        // Build the session tracker BEFORE the in-app messaging stack
        // wires up the foreground observer — that callback fans out to
        // sessionTracker?.handleForeground() so the tracker must be in
        // place when the first cold-start event fires.
        if autoTrack.contains(.lifecycle) {
            self.sessionTracker = SessionTracker(
                logger: logger,
                contextProvider: contextProvider,
                isOptedOut: { [weak self] in self?.isOptedOut ?? false },
                trackHandler: { [weak self] event in
                    await self?.track(event)
                }
            )
        }

        bootstrapInAppMessaging(
            apiKey: apiKey,
            environment: environment,
            identity: identity,
            logger: logger
        )

        // Resolve Apple Search Ads attribution (once per install) off the
        // configure path — it makes a network round-trip + may sleep between
        // 404 retries, so it must not block startup. The resolver persists the
        // result and emits an identify with the $gv_asa_* traits when matched.
        if autoTrack.contains(.appleSearchAds) {
            Task { @GalvaActor [weak self] in
                await self?.resolveAppleSearchAdsIfNeeded()
            }
        }

        // If we restored cached init data, apply its server-tuned batch
        // window to the freshly-built queue before it starts — that way the
        // first session honors yesterday's tuning instead of running on
        // bare defaults until the refresh lands.
        if let cached = initializationManager?.current {
            queue.updateBatchingWindow(
                timeWindow: cached.batchCollection.flushInterval,
                maxCount: cached.batchCollection.flushAtCount
            )
        }

        // Kick off async /sdk/initialize refresh. On success, apply the
        // server-driven batch window so server-side load management is
        // genuinely remote-controlled, and warm the StoreKit cache so
        // offer pricing is ready by the time the first in-app message
        // opens.
        if let initManager = initializationManager {
            Task { @GalvaActor [weak self] in
                await initManager.refresh()
                guard let self,
                      let live = initManager.current else { return }
                if let queue = self.queue {
                    queue.updateBatchingWindow(
                        timeWindow: live.batchCollection.flushInterval,
                        maxCount: live.batchCollection.flushAtCount
                    )
                }
                self.storeKitPrefetcher?.prefetch(productIds: live.storekitProductIds)
            }
        }

        logger.info(.configuration, "SDK configured", metadata: [
            "environment": String(describing: environment),
            "logLevel": String(describing: logLevel),
            "anonymousId": identity.anonymousId,
        ])
        await finishConfiguring(queue: queue, integrations: integrations)
    }

    /// The end of `configure()`, shared with the tests' `configureForTesting`:
    /// seed the anonymous identify, replay a deep link that arrived early, run
    /// the calls the app made meanwhile, then start the queue. Those calls
    /// don't wait for the queue to upload what a previous launch left, which
    /// can take a while. Until the queue starts, emits are only stored, so the
    /// seed identify still goes out first.
    func finishConfiguring(queue: MessageQueue, integrations: [Galva.Integration]) async {
        configured = true
        // The user opted out before this launch's queue existed, so nothing
        // purged what's on disk.
        if isOptedOut {
            try? await queue.clearQueue()
        }

        // Seed built-in traits ($gv_timezone, $gv_languageCode) for the
        // current anonymous user so the server has them before any explicit
        // identify() call.
        await identify(userId: nil, appAccountToken: nil, traits: nil)
        // Replay a deep link that arrived before configure. The seed identify
        // above does this too, but returns early when opted out — and in-app
        // messages keep working under opt-out.
        resolveDeferredDeepLinkIfReady()

        installIntegrations(integrations)
        // Run the calls the app made while configure ran.
        openStartupGate()
        await queue.startRunloop()
    }

    /// Install integrations once the SDK is configured. Each runs in its own
    /// detached task — never on GalvaActor — so a slow or long-lived
    /// integration can't hold up the SDK.
    func installIntegrations(_ integrations: [Galva.Integration]) {
        guard !integrations.isEmpty else { return }
        let context = Galva.IntegrationContext(logger: logger)
        for integration in integrations {
            logger.info(.integration, "installing integration", metadata: [
                "name": integration.name,
                "version": integration.version,
            ])
            Task.detached {
                await integration.install(context)
            }
        }
    }

    /// Wire up the InAppMessaging pipeline (API client, initialization
    /// cache, bundle cache, manager, lifecycle observer). Best-effort:
    /// any failure here only disables in-app messages; the core tracking
    /// pipeline keeps working.
    private func bootstrapInAppMessaging(
        apiKey: String,
        environment: Galva.Environment,
        identity: IdentityStore,
        logger: any GalvaLogger
    ) {
        let apiClient = APIClient(
            baseURL: environment.apiBaseURL,
            apiKey: apiKey,
            session: .shared,
            logger: logger
        )

        // Initialization cache — non-fatal if the disk path can't be made.
        let initCache: InitializationCache?
        do {
            initCache = try InitializationCache()
        } catch {
            logger.warning(.configuration, "init cache disabled (no disk)", error: error)
            initCache = nil
        }
        let initManager = InitializationManager(
            client: apiClient,
            cache: initCache,
            logger: logger
        )
        initManager.loadCached() // synchronous; primes `current`
        self.initializationManager = initManager

        // Bundle cache — non-fatal if Caches/ isn't writable. CDN URL
        // follows the configured environment so production builds never
        // accidentally pull dev bundles (and vice versa).
        let bundleCache: WebViewBundleCache?
        do {
            bundleCache = try WebViewBundleCache(
                client: apiClient,
                cdnBaseURL: environment.webviewBundleCDN,
                logger: logger
            )
        } catch {
            logger.warning(.inAppMessages, "bundle cache disabled (no disk)", error: error)
            bundleCache = nil
        }
        self.bundleCache = bundleCache

        // StoreKit warm-cache.
        self.storeKitPrefetcher = StoreKitProductPrefetcher(logger: logger)
        // Warm immediately if we have cached init data — yesterday's
        // catalog is a fine starting point on cold start. The refresh
        // task below will re-prefetch with fresh ids after the network.
        if let cached = initManager.current {
            self.storeKitPrefetcher?.prefetch(productIds: cached.storekitProductIds)
        }

        // Transaction observer — non-blocking. The first foreground
        // hook below kicks off `sweep()` which walks `Transaction.all`
        // and posts (originalTransactionId, userId) mappings so Galva's
        // backend can resolve organic / restored / family-shared
        // purchases that never see `appAccountToken`.
        self.transactionObserver = StoreKitTransactionObserver(
            client: apiClient,
            identity: identity,
            logger: logger
        )

        // Durable retry queue for `shouldRetry` apiFetch requests. Owns its
        // own SQLite store (separate failure domain from the event queue) and
        // guarantees eventual delivery across outages + launches.
        let durableRequestQueue = DurableRequestQueue.makeDefault(
            client: apiClient,
            logger: logger
        )
        self.durableRequestQueue = durableRequestQueue
        let presentedMessageLog = PresentedMessageLog()
        self.presentedMessageLog = presentedMessageLog
        // Flush any requests that survived the previous launch.
        Task { @GalvaActor [weak self] in await self?.drainDurableRequests() }

        // Manager — only constructible if both bundleCache and initManager
        // came up. Without them in-app messaging cannot function.
        guard let bundleCache else { return }
        let manager = InAppMessageManager(
            client: apiClient,
            identity: identity,
            stream: inAppMessageStream,
            bundleCache: bundleCache,
            initialization: initManager,
            logger: logger,
            isOptedOut: { [weak self] in self?.isOptedOut ?? false },
            durableRequestQueue: durableRequestQueue,
            presentedMessageLog: presentedMessageLog
        )
        self.inAppMessageManager = manager

        // Foreground observer fans out to every SDK subsystem that
        // wakes on foreground: in-app message polling, the read-only
        // StoreKit transaction sweep, and the session tracker. All
        // three run on every foreground (cold start + return from
        // background); each gates internally on the relevant config.
        let presentation = inAppMessagePresentation
        let stream = inAppMessageStream
        Task { @MainActor [weak self] in
            // `.automatic`: subscribe the delivery BEFORE the observer starts,
            // so its first foreground poll's message goes straight to the
            // presenter. `.manual`: the app reads the stream itself.
            if presentation == .automatic {
                let delivery = InAppMessageDelivery()
                delivery.start(messages: stream.makeStream()) { [weak self] message in
                    await self?.presentAutomatically(message)
                }
                self?.messageDelivery = delivery
            }

            let observer = AppLifecycleObserver { [weak self] in
                Task { @GalvaActor in
                    guard let self else { return }
                    // session_start auto-emission (gated internally on
                    // .lifecycle category — sessionTracker is `nil`
                    // when the category isn't enabled).
                    await self.sessionTracker?.handleForeground()
                    // In-app message polling. Skipping when opted out
                    // would silently break a user-facing feature, so
                    // it keeps running.
                    await self.inAppMessageManager?.poll()
                    // Transaction observer is server-bound telemetry —
                    // skip when opted out so we don't leak originalIds.
                    if !self.isOptedOut {
                        await self.transactionObserver?.sweep()
                    }
                    // Retry any durable apiFetch requests that failed earlier
                    // (network was down, app was killed mid-flight).
                    await self.drainDurableRequests()
                }
            }
            self?.lifecycleObserver = observer
            observer.start()
        }
    }

    /// Deliver what the durable apiFetch queue holds — at launch and on every
    /// foreground. Forced: both are good moments to try sooner than the
    /// backoff window, and they're naturally rate-limited.
    func drainDurableRequests() async {
        guard let durableRequestQueue else { return }
        // An opt-out made before this launch's queue existed (in an earlier
        // launch, or `setOptOut` before `configure`) hasn't purged it.
        if isOptedOut { await purgeQueuedPageAnalytics() }
        await durableRequestQueue.drain(force: true)
    }

    /// Drop the in-app page's analytics still waiting in the durable
    /// apiFetch queue, so they go out neither now nor after the user opts
    /// back in. The page's other queued requests stay, `offer_completed`
    /// among them. A dropped `offer_viewed` / `survey_viewed` would have
    /// marked its message presented on the server, so the device remembers
    /// it instead.
    private func purgeQueuedPageAnalytics() async {
        guard let durableRequestQueue else { return }
        let removed = await durableRequestQueue.removeAll {
            SDKConstants.isPageAnalytics(path: $0.path, body: $0.body)
        }
        let presented = removed.compactMap { CommunicationTrackBody($0.body)?.presentedCommunicationId }
        presentedMessageLog?.record(presented)
    }

    /// Install a custom logger after configure. The level filter set at
    /// configure-time is preserved unless `minLevel` is also supplied.
    func installLogger(_ userLogger: any GalvaLogger, minLevel: Galva.LogLevel? = nil) {
        if let minLevel { self.logLevel = minLevel }
        self.sinkLogger = userLogger
        rebuildLogger()
        logger.info(.configuration, "custom logger installed")
    }

    /// Rebuild `logger` to wrap the current `sinkLogger` at the current
    /// `logLevel`. Called whenever either changes.
    private func rebuildLogger() {
        logger.target = LevelFilterLogger(minLevel: logLevel, wrapped: sinkLogger)
    }

    /// Handle a fresh APNs device token (hex). Persists it device-scoped,
    /// stamps it onto the message context, and registers it as a push
    /// endpoint for whoever is currently identified. The token belongs to the
    /// device, so the developer calls this once per launch — the SDK keeps it
    /// associated across login / logout on its own.
    func registerDeviceToken(_ token: String) async {
        guard let identity else {
            logger.warning(.identity, "device token received before configure() — dropping")
            return
        }
        identity.setDeviceToken(token)
        // Preserve the existing UI snapshot when updating the device token.
        let snapshot = contextProvider?.snapshot ?? .empty
        self.contextProvider = ContextProvider(deviceToken: token, snapshot: snapshot)
        logger.info(.identity, "device token registered")
        await registerCurrentDeviceTokenEndpoint()
    }

    /// (Re)register the device's stored push token as an endpoint for the
    /// CURRENT identity. Runs after a fresh token arrives and after any
    /// identity change (login / logout) so every user the device serves is
    /// reachable — the developer never re-sends the token per user. No-op
    /// when no token has been received yet.
    private func registerCurrentDeviceTokenEndpoint() async {
        guard let token = identity?.deviceToken else { return }
        await createEndpoint(.pushNotification(platform: .apns, token: token))
    }

    // MARK: Deep links

    /// A Galva deep link parsed before the SDK could act on it — e.g. an
    /// `openCommunication` link that arrived before the user was identified.
    /// Held until `configure()` + `identify()` make resolution possible, then
    /// replayed once by `resolveDeferredDeepLinkIfReady()`. Latest-wins: a
    /// newer deferred link replaces an unresolved older one. Readable in tests
    /// (`@testable`) to assert the defer → replay state machine.
    private(set) var deferredDeepLink: DeepLink?

    /// Router for incoming Galva deep links, forwarded from
    /// `Galva.handleOpenURL(_:)` (called from a SwiftUI `onOpenURL`, or by the
    /// UIKit delegate mirrors in `Galva+OpenURL.swift`). The
    /// caller has already confirmed the `gv` scheme; here we parse the URL
    /// into a typed `DeepLink` and route it — dispatching now, or deferring
    /// until the SDK can resolve it (see `route(_:)`).
    ///
    /// On a parse failure we log the detailed reason (unknown action, missing
    /// parameter, …) so a misconfigured campaign link is debuggable — but only
    /// the scheme + reason, never the full URL or parameter values, which can
    /// carry tokens.
    func handleOpenURL(_ url: URL) async {
        switch DeepLink.parse(url) {
        case .success(let link):
            await route(link)
        case .failure(let reason):
            logger.warning(.lifecycle, "deep link ignored", metadata: [
                "scheme": url.scheme ?? "<none>",
                "reason": reason.description,
            ])
        }
    }

    /// Dispatch a parsed deep link now, or defer it when the SDK can't resolve
    /// it yet. `openCommunication` resolves a user-targeted communication, so
    /// it needs an identified user — a link that arrives before `identify()`
    /// (or before `configure()`) is held and replayed by
    /// `resolveDeferredDeepLinkIfReady()` once identity is available.
    private func route(_ link: DeepLink) async {
        guard canResolve(link) else {
            deferredDeepLink = link
            logger.info(.lifecycle, "deep link deferred", metadata: [
                "action": link.actionName,
                "reason": configured ? "awaiting identify" : "awaiting configure",
            ])
            return
        }
        await dispatch(link)
    }

    /// Whether `link` can be resolved right now: `configure()` has run, and —
    /// for routes that target a specific user — the user is identified.
    private func canResolve(_ link: DeepLink) -> Bool {
        guard configured else { return false }
        if link.requiresIdentity, !isIdentified { return false }
        return true
    }

    /// `true` once the user has an end-user id (a real `identify(userId:)`,
    /// or a persisted id restored at `configure()`). Anonymous users are not
    /// identified.
    private var isIdentified: Bool { identity?.endUserId != nil }

    /// Dispatch a deep link to its route handler. The caller guarantees the
    /// link is resolvable (`canResolve`). Each `case` maps to a handler in a
    /// `DeepLink+<Route>.swift` extension.
    private func dispatch(_ link: DeepLink) async {
        logger.info(.lifecycle, "deep link", metadata: ["action": link.actionName])
        switch link {
        case let .openCommunication(communicationId, parameters):
            await handleOpenCommunication(communicationId: communicationId,
                                          parameters: parameters)
        }
    }

    /// Replay a deferred deep link once the SDK can resolve it — called after
    /// `identify()` and at the end of `configure()` (covering a returning
    /// identified user whose id was restored from disk, opted out or not).
    /// No-op when nothing is pending or resolution still isn't possible.
    /// Clears the slot synchronously, then dispatches on a detached actor task
    /// so a long present flow never blocks the `identify()` / `configure()`
    /// caller.
    func resolveDeferredDeepLinkIfReady() {
        guard let deferred = deferredDeepLink, canResolve(deferred) else { return }
        deferredDeepLink = nil
        logger.info(.lifecycle, "resolving deferred deep link", metadata: [
            "action": deferred.actionName,
        ])
        Task { @GalvaActor [weak self] in
            await self?.dispatch(deferred)
        }
    }

    // MARK: Identify / Logout

    func identify(
        userId: String?,
        appAccountToken: UUID?,
        traits: [String: AnyJSONValue]?
    ) async {
        guard !isOptedOut else {
            logger.debug(.identity, "identify dropped (opted out)", metadata: [
                "userId": userId ?? "<none>",
            ])
            return
        }
        guard let queue, let identity, let contextProvider else {
            logger.warning(.identity, "identify called before configure() — dropping")
            return
        }
        logger.debug(.identity, "identify", metadata: [
            "userId": userId ?? "<none>",
            "hasTraits": traits.map { String($0.count) } ?? "0",
            "hasAccountToken": appAccountToken == nil ? "false" : "true",
        ])
        // Track whether this call is a real login transition (the user
        // binding actually changes) so we can re-associate the device push
        // token with the new user afterwards.
        var userDidChange = false
        // One identified user replaced by another (not a first login): the
        // previous user's token override and in-app state don't carry over.
        var userDidSwitch = false
        if let userId {
            // Emit a higher-level state-transition log when the end-user
            // binding actually changes (was nil → now set, or switched users)
            // so the default-level trace can distinguish a real identify from
            // the per-trait-update calls that also flow through here.
            let previous = identity.endUserId
            if previous != userId {
                userDidChange = true
                userDidSwitch = previous != nil
                logger.info(.identity, "endUserId changed", metadata: [
                    "from": previous ?? "<anonymous>",
                    "to": userId,
                ])
            }
            identity.setEndUserId(userId)
            setCachedEndUserId(userId)
            if userDidSwitch {
                // Now, not after the emit below, which can suspend for an upload.
                resetUserScopedState()
                // A token passed with this identify replaces the override below.
                if appAccountToken == nil {
                    identity.setAppAccountToken(nil)
                    setCachedAppAccountToken(identity.purchaseAttributionToken)
                }
            }
        }

        var mergedTraits = traits ?? [:]
        // Reject an invalid email profile trait ($gv_email — set via
        // AppUser.set(.email, …)) at ingestion: drop just that key so a bad
        // address never reaches the server, while the rest of the identify
        // (userId, other traits) still goes through.
        if case .string(let email)? = mergedTraits[BuiltInTraitKey.email], !EmailValidator.isValid(email) {
            logger.warning(.identity, "identify — dropped invalid $gv_email trait")
            mergedTraits[BuiltInTraitKey.email] = nil
        }
        if let token = appAccountToken {
            // Persist on the identity store so StoreKit purchases pick
            // the override up automatically — not just sent as a trait.
            identity.setAppAccountToken(token)
            // Keep the public `AppUser.appAccountToken` mirror in step with the
            // override (resolves to `token` now that the override is set).
            setCachedAppAccountToken(identity.purchaseAttributionToken)
            mergedTraits[BuiltInTraitKey.appAccountToken] = .string(token.uuidString.lowercased())
        }
        // Auto-attach device-derived built-in traits on every identify so the
        // server sees them for both anonymous and identified users. Caller-
        // supplied values win — host apps with an in-app language/timezone
        // picker can pass `.timezone` / `.languageCode` to override.
        for (key, value) in Self.deviceTraits() {
            if mergedTraits[key] == nil {
                mergedTraits[key] = value
            }
        }
        // Re-attach resolved Apple Search Ads traits ($gv_asa_*) on every
        // identify so a later login carries the install's attribution. Distinct
        // key namespace, so this never collides with caller / device traits.
        for (key, value) in identity.appleSearchAdsTraits {
            if mergedTraits[key] == nil {
                mergedTraits[key] = value
            }
        }

        let msg = Message(
            anonymousId: identity.anonymousId,
            endUserId: identity.endUserId,
            context: contextProvider.currentContext(),
            body: .identify(traits: mergedTraits.isEmpty ? nil : mergedTraits)
        )
        await queue.emit(msg)

        // A new user just logged in — re-associate the device's push token
        // with them so they're reachable without the developer re-sending it.
        if userDidChange {
            await registerCurrentDeviceTokenEndpoint()
        }

        // A deep link may have arrived before we had an identity to resolve
        // its communication against. Now that identify has run, replay it if
        // resolution is possible (guarded inside — the anonymous seed identify
        // from configure() won't flush an identity-requiring link).
        resolveDeferredDeepLinkIfReady()
    }

    /// Built-in traits sourced from the device on every identify. Keys come
    /// from `BuiltInTraitKey` so they stay in sync with the OpenAPI `$gv_*`
    /// taxonomy and the typed `AppUserTraits` setters.
    private static func deviceTraits() -> [String: AnyJSONValue] {
        var out: [String: AnyJSONValue] = [
            BuiltInTraitKey.timezone: .string(TimeZone.current.identifier)
        ]
        if let lang = Locale.current.languageCode, !lang.isEmpty {
            out[BuiltInTraitKey.languageCode] = .string(lang)
        }
        return out
    }

    func logOut() async {
        guard let identity else {
            logger.warning(.identity, "logOut called before configure() — dropping")
            return
        }
        logger.info(.identity, "logOut", metadata: [
            "previousEndUserId": identity.endUserId ?? "<anonymous>",
        ])
        identity.setEndUserId(nil)
        identity.rotateAnonymousId()
        setCachedEndUserId(nil)
        // rotateAnonymousId() also cleared the override, so the resolved token
        // is now the fresh anonymousId-as-UUID — refresh the public mirror.
        setCachedAppAccountToken(identity.purchaseAttributionToken)
        // The post-logout anonymous user starts clean.
        resetUserScopedState()
        // Seed built-in traits for the freshly-rotated anonymous user.
        await identify(userId: nil, appAccountToken: nil, traits: nil)
        // Re-associate the device's push token with the new anonymous identity
        // — the token is device-scoped, so the post-logout user stays reachable
        // without the developer re-sending it. (The seed identify above is a
        // nil-userId call, so it doesn't trigger the login-transition path.)
        await registerCurrentDeviceTokenEndpoint()
    }

    /// Clear in-memory caches scoped to the previous identity, on `logOut()`
    /// and when `identify` switches users. In-app message dedupe + resolved-
    /// payload cache wouldn't apply to the new user, and a message held for
    /// the app's (not yet started) `.manual` loop was addressed to the old
    /// one. The transaction-observer dedupe must clear so the device's full
    /// historical mapping is re-posted for the new identity.
    ///
    /// Synchronous, so it lands in the same step as the identity change: a
    /// poll for the previous identity that returns later is dropped, and one
    /// started later is the new identity's. The held-message discard is
    /// queued on the main actor now, ahead of anything such a poll publishes.
    private func resetUserScopedState() {
        inAppMessageManager?.reset()
        let stream = inAppMessageStream
        Task { @MainActor in stream.discardHeldMessage() }
        transactionObserver?.reset()
    }

    // MARK: Transaction reconciliation

    /// Force an off-cycle sweep of `Transaction.all` and re-post the
    /// `(originalTransactionId, userId)` mapping table. Normal operation
    /// never needs this — the foreground lifecycle covers every
    /// transaction the device can see. Use it for:
    ///   • Tight-loop billing flows that complete in the same session
    ///     a foreground event would naturally cover (e.g. user just
    ///     finished a host-app paywall checkout and we want the bundle
    ///     to read fresh entitlement immediately).
    ///   • Support workflows that need a "Restore Purchases" guarantee.
    /// Idempotent: safe to call repeatedly.
    func reconcileTransactions() async {
        guard !isOptedOut else {
            logger.debug(.purchases, "reconcileTransactions skipped (opted out)")
            return
        }
        await transactionObserver?.sweep()
    }

    // MARK: Track

    /// Emit a strongly-typed event (`AppEvents.Event`). Mirrors the public
    /// `AppEvents.track(_:)` but on this instance so internal callers (e.g.
    /// `SessionTracker` emitting `SessionStartEvent`) go through the typed path.
    /// Built-in events live in `BuiltInEvents.swift`.
    func track<E: AppEvents.Event>(_ event: E) async {
        await track(event: event.eventName, properties: event.attributes?.mapValues { AnyJSONValue($0) })
    }

    func track(event: String, properties: [String: AnyJSONValue]?) async {
        guard !isOptedOut else {
            logger.debug(.identity, "track dropped (opted out)", metadata: ["event": event])
            return
        }
        guard let queue, let identity, let contextProvider else {
            logger.warning(.identity, "track called before configure() — dropping", metadata: ["event": event])
            return
        }
        logger.debug(.identity, "track", metadata: [
            "event": event,
            "propsCount": properties.map { String($0.count) } ?? "0",
        ])
        let msg = Message(
            anonymousId: identity.anonymousId,
            endUserId: identity.endUserId,
            context: contextProvider.currentContext(),
            body: .track(event: event, properties: properties)
        )
        await queue.emit(msg)
    }

    // MARK: Communication endpoints

    func createEndpoint(_ endpoint: CommunicationEndpoint) async {
        guard !isOptedOut else {
            logger.debug(.identity, "createEndpoint dropped (opted out)", metadata: [
                "channel": endpoint.channelType.rawValue,
            ])
            return
        }
        guard let queue, let identity, let contextProvider else {
            logger.warning(.identity, "createEndpoint called before configure() — dropping")
            return
        }
        logger.debug(.identity, "createEndpoint", metadata: [
            "channel": endpoint.channelType.rawValue,
        ])
        let msg = Message(
            anonymousId: identity.anonymousId,
            endUserId: identity.endUserId,
            context: contextProvider.currentContext(),
            body: .createCommunicationEndpoint(endpoint)
        )
        await queue.emit(msg)
    }

    // MARK: In-app messages

    /// `.automatic` presentation: show `message` on the app's active window
    /// scene. A failure — no window yet, the message is no longer valid, its
    /// page can't download — is logged and nothing appears, the same as a
    /// deep link that can't present; a later poll may deliver it again.
    func presentAutomatically(_ message: InAppMessages.Message) async {
        #if canImport(UIKit) && canImport(WebKit)
        do {
            try await showInAppMessage(message)
        } catch {
            logger.warning(.inAppMessages, "in-app message not shown", metadata: [
                "messageId": message.id,
            ], error: error)
        }
        #else
        logger.debug(.inAppMessages, "in-app message not shown — automatic presentation needs UIKit", metadata: [
            "messageId": message.id,
        ])
        #endif
    }

    #if canImport(UIKit) && canImport(WebKit)
    /// Drive the WebView overlay for a single message. Throws an
    /// `InAppMessages.Error` if the SDK is not configured, or the message
    /// can't be resolved, downloaded or presented.
    func showInAppMessage(
        _ message: InAppMessages.Message,
        in scene: UIWindowScene? = nil,
        deepLinkParameters: [String: String] = [:]
    ) async throws {
        guard configured, let manager = inAppMessageManager else {
            throw InAppMessages.Error.notConfigured
        }
        // Claim the stint's display slot BEFORE any async work — this is what
        // suppresses in-app message fetching for the whole deep-link flight
        // (`poll()` skips the network entirely while the slot is pending/used).
        // Runs on GalvaActor, the same isolation as the poll's slot checks, so
        // the claim and the fetch gating can never race.
        manager.claimDisplaySlot(messageId: message.id)

        // Snapshot the current StoreKit product summary on the GalvaActor
        // BEFORE hopping to MainActor — the prefetcher is actor-isolated.
        // It crosses as `[String: AnyJSONValue]` (a Sendable, structured JSON
        // value), NOT a pre-serialized string: the presenter / factory owns
        // serialization at the `window.galvaProducts` injection boundary.
        let products = storeKitPrefetcher?.currentSummaryObject() ?? [:]

        do {
            guard let presenter = await inAppMessagePresenter() else {
                throw InAppMessages.Error.notConfigured
            }
            try await presenter.show(
                message: message,
                in: scene,
                prefetchedProducts: products,
                deepLinkParameters: deepLinkParameters
            )
        } catch {
            // Nothing was shown — restore the stint's budget so polling can
            // resume on the next return event / explicit check, and let that
            // poll deliver this message again if it might show then.
            manager.presentationFailed(messageId: message.id, error: error)
            throw InAppMessages.Error(error)
        }
    }

    /// The presenter every UIKit sheet goes through, messages and Cancel
    /// Flows alike, so at most one is on screen. Built on first use; `nil`
    /// before configure() lands.
    func inAppMessagePresenter() async -> InAppMessagePresenter? {
        guard configured,
              let manager = inAppMessageManager,
              let bundleCache,
              let identity else {
            return nil
        }
        // The prefetcher crosses the hop as a sendable reference
        // (GalvaActor-isolated class; its methods are only called through
        // await).
        let prefetcher = storeKitPrefetcher
        let logger = self.logger
        return await MainActor.run {
            if let existing = self.presenter { return existing }
            let presenter = InAppMessagePresenter(
                messageManager: manager,
                identity: identity,
                bundleCache: bundleCache,
                storeKitPrefetcher: prefetcher,
                logger: logger
            )
            self.presenter = presenter
            return presenter
        }
    }

    /// SwiftUI entry point. Resolves the message payload, downloads the
    /// HTML bundle, snapshots the StoreKit product catalog, and builds
    /// the `WKWebView` + `NativeBridge` on the main actor — then hands
    /// them back to the SwiftUI coordinator (which mounts the WebView
    /// inside `.sheet(item:)` via a `UIViewRepresentable`).
    ///
    /// Unlike `showInAppMessage(_:in:)`, this method does NOT call
    /// UIKit's `present(animated:)` — SwiftUI owns the sheet
    /// presentation. The `host` is wired into the bridge so
    /// `galva.ready()` and `galva.dismiss(reason:)` route back into the
    /// coordinator's `@Published` state and dismissal binding.
    ///
    /// Throws `InAppMessages.Error` on failure: `notConfigured`,
    /// `messageNotFound`, `requestFailed`, or `bundleUnavailable`. The
    /// caller surfaces these by clearing the presenting binding (which
    /// dismisses the sheet).
    func prepareInAppMessage(
        _ message: InAppMessages.Message,
        host: any InAppMessageHost
    ) async throws -> PreparedInAppMessage {
        guard configured,
              let manager = inAppMessageManager,
              let bundleCache,
              let identity else {
            throw InAppMessages.Error.notConfigured
        }
        let snapshotLogger = logger

        // 1. Resolve payload — also caches it for the bridge's
        //    `getMessageData()` to serve immediately.
        // 2. Resolve / download the bundle file URL.
        //    On failure no sheet appears: roll back as `showInAppMessage`
        //    does, so a later poll can deliver the message again if it might
        //    show then.
        let webviewVersion: String
        let bundleURL: URL
        do {
            guard let version = try await manager.resolve(messageId: message.id) else {
                throw InAppMessageError.messageNotFound
            }
            webviewVersion = version
            do {
                bundleURL = try await bundleCache.bundleURL(for: version)
            } catch {
                throw InAppMessageError.bundleUnavailable
            }
        } catch {
            manager.presentationFailed(messageId: message.id, error: error)
            throw InAppMessages.Error(error)
        }

        // 3. Snapshot StoreKit products + prefetcher reference on the
        //    GalvaActor before crossing to MainActor. Products cross as a
        //    Sendable `[String: AnyJSONValue]`; the factory serializes them
        //    at the `window.galvaProducts` injection boundary.
        let products = storeKitPrefetcher?.currentSummaryObject() ?? [:]
        let prefetcher = self.storeKitPrefetcher

        // 4. Mark active: spends the stint's display slot and records the
        //    message as presented, so later polls and deep links don't
        //    surface it again. Synchronous — we're already on the
        //    GalvaActor with the manager.
        manager.setActiveMessageId(message.id)

        // 5. Build the WebView + bridge on the main actor — with the same
        //    navigation policy as the UIKit sheet — and hand the pair back.
        //    The coordinator retains both for the lifetime of the sheet.
        return await MainActor.run {
            let (webView, bridge) = InAppMessageWebViewFactory.make(
                messageId: message.id,
                bundleURL: bundleURL,
                messageManager: manager,
                identity: identity,
                storeKitPrefetcher: prefetcher,
                host: host,
                prefetchedProducts: products,
                logger: snapshotLogger
            )
            // NOTE: the bundle is NOT loaded here. The coordinator loads it from
            // the sheet's `onAppear`, so the page boots (and reads safe-area
            // insets) only once the WebView is in the sheet's window — otherwise
            // getPageContext() could read `.zero` insets off-screen.
            snapshotLogger.info(.inAppMessages, "SwiftUI sheet preparing", metadata: [
                "messageId": message.id,
                "version": webviewVersion,
            ])
            return PreparedInAppMessage(webView: webView, bridge: bridge, bundleURL: bundleURL)
        }
    }

    /// Clear the active message id. Called by the SwiftUI coordinator on
    /// dismiss so, with nothing on screen, the next return event's poll can
    /// reset the stint's display slot.
    func clearActiveMessage() async {
        inAppMessageManager?.setActiveMessageId(nil)
    }
    #endif
}
