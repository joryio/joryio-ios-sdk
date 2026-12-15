import Foundation
import UIKit

/// Manages in-app messaging campaigns
class InAppMessagingManager {
    private let networkClient: NetworkClient
    private let storage: StorageManager
    private let identityManager: IdentityManager
    private let sessionManager: SessionManager
    private let logger: Logger

    // All mutable state below is shared across concurrent Tasks (foreground
    // sync, push-tap sync, event triggers, the host app's own calls). Every
    // read/write goes through `stateLock`, so the check-then-set of
    // `isDisplaying` is atomic (no two messages at once) and the dictionaries
    // can't hit an exclusive-access crash.
    private let stateLock = NSLock()
    private var activeCampaigns: [InAppCampaign] = []
    /// Form tokens of messages presented or handed to the host, by campaign
    /// id: a re-check campaign gets its token from the display-time resolve,
    /// which is not in `activeCampaigns` (BACKLOG D371 item 4).
    private var presentedFormTokens: [String: String] = [:]
    /// Delivery tokens of presented messages, for a game block's play (BACKLOG D586).
    private var presentedDeliveryTokens: [String: String] = [:]
    private var displayedCampaigns: Set<String> = []
    private var campaignImpressions: [String: [Date]] = [:]
    private var lastSyncTime: Date?
    private var isDisplaying = false
    /// Which campaign holds the display slot, so only that one can free it.
    private var slotCampaignId: String?
    /// The campaign a HOST renderer currently holds, until it reports
    /// displayed or dismissed (see trackHostImpression).
    private var hostHeldCampaignId: String?
    /// Bumped by clear(): a delayed display or a follow-up evaluation that
    /// wakes after a reset finds a different generation and does nothing.
    private var generation = 0
    /**
     Is a sync IN FLIGHT right now?

     Distinct from `lastSyncTime`, and both are needed. `lastSyncTime` is only
     written once the response comes back, so it says nothing about the window
     between issuing a request and receiving it - and that window is where two
     callers collide.

     Observed on production 2026-08-31: every launch produced a PAIR of
     `/v1/in-app/sync` requests 40ms apart. The web SDK has always claimed an
     in-flight flag before its request (`isSyncing`).
     */
    private var isSyncing = false
    /**
     Bumped whenever the answer a sync in flight would bring has become
     WRONG: reset(), wipeData(), identify(), a consent or opt-out change. A
     response that started under an older value is discarded (SDK contract
     26) - it used to install the previous user's campaigns for the next one.
     */
    private var syncEpoch = 0
    /**
     Bumped by `invalidate()` - identify() without a reset, an opt-out, a
     consent change - and by clear(). A message waiting on its display delay
     checks it when it wakes: one claimed for the previous identity, or
     before the person opted out, is not shown (contract v4, 43; scan 4,
     M5). Separate from `generation`, which also decides who may free the
     display slot: a message already ON SCREEN keeps the slot until it is
     dismissed.
     */
    private var displayEpoch = 0
    /// The host reported `displayed` for the campaign it holds: it keeps the
    /// display slot until it reports `dismissed` (no 30-second fallback).
    private var hostReportedDisplayed = false
    /// One per hand-off, so a fallback timer can only release the hand-off
    /// it was started for.
    private var hostHoldToken = 0

    // MARK: Display dwell (InAppDisplay.IN_APP_DISPLAY_DWELL_MS)

    /// A message the SDK drew, and whether it has COUNTED as displayed yet.
    private struct DrawnMessage {
        let campaign: InAppCampaign
        var counted: Bool
    }
    /// SDK-drawn messages on screen. One reaches `counted` only after it was
    /// on screen for the dwell while the app was active, or the person
    /// clicked or dismissed it - never merely because it was put on screen.
    private var sdkDrawn: [String: DrawnMessage] = [:]
    /// Drawn messages that were dropped (reset, identity, opt-out or consent
    /// change) before they counted: their later dismissal reports nothing.
    private var removedUnseen: Set<String> = []
    /// One per dwell timer start; a timer waking to a different value does
    /// nothing. Bumped when the app resigns active, so leaving the app before
    /// the dwell never counts.
    private var dwellToken = 0
    /// The window the SDK drew into, to tell whether the message is still up.
    private weak var drawnWindow: UIWindow?
    /// A campaign not drawn because the screen never settled: tried again when
    /// the app next becomes active.
    private var deferredForStability: String?
    private var lifecycleObservers: [NSObjectProtocol] = []

    /// The clock behind `time_on_screen` triggers (ScreenClock.swift).
    var screenClock = ScreenClock()
    /// The pending time_on_screen check, on the main queue.
    private var screenCheck: DispatchWorkItem?

    /// Dwell length in seconds. A seam for tests; the rule is the constant.
    var displayDwellSeconds: TimeInterval = Double(InAppDisplay.IN_APP_DISPLAY_DWELL_MS) / 1000
    /// How long to wait for the screen to settle before giving up (the
    /// campaign stays eligible), and how often to look.
    var hostStableTimeoutSeconds: TimeInterval = 10
    var hostStablePollSeconds: TimeInterval = 0.25
    /// Test seams: replace the UIKit probes.
    var appActiveOverrideForTesting: (() -> Bool)?
    var hostStableOverrideForTesting: (() -> Bool)?
    var messageOnScreenOverrideForTesting: (() -> Bool)?
    /// Test seam: stands in for window + presenter. Returns whether it drew.
    var drawOverrideForTesting: ((InAppCampaign) -> Bool)?
    /// `InAppConfig.holdInAppMessagesForHandler`: true from initialize() until
    /// the host first sets or clears its renderer. While true, a message that
    /// is ready is parked in `heldForHandler` instead of being drawn.
    private var holdingForHandler: Bool
    /// The message parked by the hold. It keeps the display slot (one message
    /// at a time, as on every route); nothing is spent or reported until it
    /// is handed to the host renderer or, after a clear, drawn by the SDK.
    private var heldForHandler: HeldForHandler?
    /// A parked message and WHO it was chosen for: delivered only to that same
    /// person (anonymous id and user id unchanged) and only while fresh. Every
    /// identity, opt-out and consent change also drops it outright
    /// (`invalidate()`, `clear()`); this is the second line of defence.
    private struct HeldForHandler {
        let campaign: InAppCampaign
        let generation: Int
        let epoch: Int
        let anonymousId: String
        let userId: String?
        let heldAt: Date
    }
    /// A forced sync was asked for while one was in flight. That request
    /// used to be skipped, so the in-flight (stale) answer won; it now runs
    /// right after.
    private var syncAgainRequested = false

    // Configuration
    /// Minimum seconds between AUTOMATIC syncs (foreground, launch). From
    /// `InAppConfig.syncInterval`, which used to be accepted and ignored while
    /// a hardcoded 300 applied. A forced sync (identify, reset, a watched
    /// attribute, a push tap) bypasses it.
    private let syncInterval: TimeInterval
    /// `InAppConfig.enabled`. False: no sync, no display, nothing reported.
    private let enabled: Bool
    private let callbacks: InAppCallbacks

    /// Minimum gap between DIFFERENT campaigns, in seconds. A default the sync
    /// response overwrites with the workspace's configured gap.
    private var minDelayBetweenMessages: TimeInterval = 3

    /// Attributes that a differential-sync campaign is waiting on.
    private var watchedAttributes: Set<String> = []
    private var lastDisplayTime: Date?

    /// May the SDK talk to the server about in-app at all right now? False
    /// while opted out or while tracking consent is not granted: no sync, no
    /// impressions. Set by the SDK facade.
    var canSync: () -> Bool = { true }

    /// Run `body` while holding `stateLock`. NOT reentrant - never call another
    /// `withState` (or a locking method) from inside `body`.
    private func withState<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    /// See InAppConfig.allowHtmlJsInAppMessages. Passed in rather than read
    /// from a global so the display path has no way to forget to check it.
    private let allowHtmlJsInAppMessages: Bool

    /// See InAppConfig.allowCustomScriptsInAppMessages: `content.script` is
    /// reported only with this AND allowHtmlJsInAppMessages on.
    private let allowCustomScriptsInAppMessages: Bool

    init(
        networkClient: NetworkClient,
        storage: StorageManager,
        identityManager: IdentityManager,
        sessionManager: SessionManager,
        logger: Logger,
        allowHtmlJsInAppMessages: Bool = false,
        enabled: Bool = true,
        syncInterval: TimeInterval = InAppConfig.defaultSyncInterval,
        callbacks: InAppCallbacks = InAppCallbacks(),
        holdInAppMessagesForHandler: Bool = false,
        allowCustomScriptsInAppMessages: Bool = false
    ) {
        self.holdingForHandler = holdInAppMessagesForHandler
        self.allowCustomScriptsInAppMessages = allowCustomScriptsInAppMessages
        self.networkClient = networkClient
        self.storage = storage
        self.identityManager = identityManager
        self.sessionManager = sessionManager
        self.logger = logger
        self.allowHtmlJsInAppMessages = allowHtmlJsInAppMessages
        self.enabled = enabled
        self.syncInterval = max(0, syncInterval)
        self.callbacks = callbacks

        loadCachedData()
        observeAppLifecycle()
    }

    deinit {
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    /// Leaving the app stops a dwell; coming back starts it again from zero
    /// for a message still on screen, and retries one that never got a
    /// settled screen.
    private func observeAppLifecycle() {
        let center = NotificationCenter.default
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            lifecycleObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.appLeftForeground()
            })
        }
        lifecycleObservers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.appBecameActive()
        })
    }

    func appLeftForeground() {
        withState { dwellToken += 1 }
        // Background time does not count toward time_on_screen.
        screenClock.pause()
        cancelScreenCheck()
    }

    func appBecameActive() {
        startDwell()
        screenClock.resume()
        scheduleScreenCheck()
        let deferred = withState { () -> String? in
            defer { deferredForStability = nil }
            return deferredForStability
        }
        if let deferred {
            Task { [weak self] in await self?.displayFirstEligible(from: { $0.id == deferred }) }
        }
    }

    // MARK: - Campaign Sync

    /// Sync in-app campaigns from backend.
    /// - Parameter force: skip the `syncInterval` throttle. Used when the
    ///   answer has just changed - identify, reset, a watched attribute, a
    ///   push tap. The in-flight guard still applies.
    func syncCampaigns(force: Bool = false) async {
        guard enabled else {
            logger.debug("In-app messaging is disabled (InAppConfig.enabled = false); not syncing")
            return
        }
        guard canSync() else {
            logger.debug("Not syncing in-app campaigns: opted out or consent not granted")
            return
        }
        let sessionId = sessionManager.getSessionId()

        // Check AND CLAIM in one locked block, exactly like the display slot in
        // evaluateAndDisplay. Reading the guard and taking it in separate steps
        // is what let two callers through.
        let claim = withState { () -> (skip: String?, epoch: Int) in
            if isSyncing {
                // Forced: the answer has changed; run again once this one is
                // done rather than letting the in-flight answer stand.
                if force { syncAgainRequested = true }
                return ("a sync is already in flight", syncEpoch)
            }
            if !force, let lastSync = lastSyncTime, Date().timeIntervalSince(lastSync) < syncInterval {
                return ("last sync was too recent", syncEpoch)
            }
            isSyncing = true
            return (nil, syncEpoch)
        }
        if let skipReason = claim.skip {
            logger.debug("Skipping sync, \(skipReason)")
            return
        }

        var stale = false
        do {
            // Released on EVERY exit - a sync that fails must not wedge the flag on.
            defer { withState { isSyncing = false } }
            stale = await performSync(sessionId: sessionId, epoch: claim.epoch)
        }

        // Read AFTER the release: a forced request that came in before it set
        // the flag; one that came in after it found the guard free and ran
        // its own sync.
        let again: Bool = withState {
            let again = syncAgainRequested
            syncAgainRequested = false
            return again
        }
        if again || stale {
            await syncCampaigns(force: true)
        }
    }

    /// The answer a sync in flight would bring, and a display waiting on its
    /// delay, are no longer the right ones: identify(), an opt-out or opt-in,
    /// a consent change. See `syncEpoch` and `displayEpoch`.
    func invalidate() {
        withState {
            syncEpoch += 1
            displayEpoch += 1
            dropUncountedLocked()
            // A message parked for the host was chosen for the previous
            // identity or decision: dropped, and its slot freed.
            if let held = heldForHandler {
                heldForHandler = nil
                releaseSlotLocked(campaignId: held.campaign.id, generation: held.generation)
            }
        }
    }

    /// - Returns: true when the answer was discarded as stale, so the caller
    ///   asks again for the current identity.
    @discardableResult
    private func performSync(sessionId: String, epoch: Int) async -> Bool {
        do {
            let request = SessionSyncRequest(
                userId: identityManager.getUserId() ?? "",
                anonymousId: identityManager.getAnonymousId(),
                sessionId: sessionId,
                attributes: identityManager.getUserAttributes(),
                // Only what the server has not acknowledged. Everything else
                // is already in the stored profile.
                pendingAttributes: identityManager.pending.pendingAttributes(),
                // Derived from the live flag, not hardcoded, so the server's
                // picture cannot drift from what this manager will actually do
                // when a campaign arrives. hostCapabilities wins when a host
                // renders: the list below describes THIS SDK's views.
                // `placements` + `content.data`: this build draws placements and
                // hands their data to the app; `cards`: it reads the card feed -
                // the words every SDK sends.
                // `screen_context`: this manager runs the screen clock for
                // `time_on_screen` triggers - also when a host draws, because
                // the triggers are still evaluated here.
                // `content.game`: the built-in HTML renderer runs the game
                // block runtime (BACKLOG D586); a host renderer does not.
                // `content.embed`: the HTML renderer lets the embed allow-list
                // (YouTube, Vimeo, ...) play; `content.script`: it runs the
                // author code of a message the server marked `customCode` -
                // only with allowCustomScriptsInAppMessages on as well.
                capabilities: Self.withScreenContext(hostCapabilities.map {
                    Self.narrowHostCapabilities($0, allowHtml: allowHtmlJsInAppMessages, allowCustomScripts: allowCustomScriptsInAppMessages)
                } ?? (allowHtmlJsInAppMessages
                    ? Self.builtInCapabilities(allowHtml: true, allowCustomScripts: allowCustomScriptsInAppMessages)
                    : Self.builtInCapabilities(allowHtml: false, allowCustomScripts: false)))
            )

            logger.debug("Syncing in-app campaigns...")
            let response = try await networkClient.syncInAppCampaigns(request)

            if response.success {
                let current: Bool = withState {
                    guard syncEpoch == epoch else { return false }
                    activeCampaigns = response.campaigns
                    lastSyncTime = Date()
                    // Collect what differential-sync campaigns watch;
                    // setAttributes re-syncs when one of them changes.
                    watchedAttributes = Set(
                        response.campaigns
                            .filter { $0.evaluationMode == "differential-sync" }
                            .flatMap { $0.watchedAttributes ?? [] }
                    )
                    // The workspace's configured gap between campaigns, in SECONDS.
                    if let gap = response.delayBetweenCampaigns, gap >= 0 {
                        minDelayBetweenMessages = TimeInterval(gap)
                    }
                    return true
                }
                guard current else {
                    logger.debug("Discarding an in-app sync answer that started before a reset, identify or consent change")
                    return true
                }

                storage.cacheCampaigns(response.campaigns)
                logger.info("Synced \(response.campaigns.count) in-app campaigns")

                await evaluateAndDisplay()
                scheduleScreenCheck()
            } else {
                logger.error("Campaign sync failed: \(response.error ?? "Unknown error")")
            }
        } catch {
            logger.error("Failed to sync campaigns: \(error.localizedDescription)")
        }
        return false
    }

    // MARK: - Campaign Evaluation

    /// Evaluate the campaigns that display ON SYNC and show the best one.
    private func evaluateAndDisplay() async {
        await displayFirstEligible(from: { Self.displaysOnSync($0) })
    }

    /**
     The ONE path to the screen.

     Every trigger - sync, an event, a push tap, an attribute threshold - goes
     through here, so every one of them is subject to the same gates: the
     single display slot, the gap between campaigns, the show-once default, the
     frequency cap, and impression recording.

     The event, push-tap and threshold triggers used to call presentCampaign
     directly. They skipped all of that: a "3 per day" campaign triggered by
     `add_to_cart` displayed every time the event fired, two messages could
     stack, and nothing was counted, so reporting showed zero displays for a
     message users saw constantly.
     */
    private func displayFirstEligible(from matches: (InAppCampaign) -> Bool) async {
        guard enabled, canSync() else { return }

        // Atomically decide whether we may display and, if so, claim the slot.
        // The display epoch the claim was made in (see `displayEpoch`).
        var claimEpoch = 0
        let claimed: (campaign: InAppCampaign, generation: Int)? = withState {
            guard !isDisplaying else {
                logger.debug("Already displaying a message, skipping evaluation")
                return nil
            }

            // Check minimum delay between messages
            if let lastDisplay = lastDisplayTime,
               Date().timeIntervalSince(lastDisplay) < minDelayBetweenMessages {
                logger.debug("Too soon since last message")
                return nil
            }

            // `displayedCampaigns` is a PERSISTED show-once-ever set. When a
            // campaign carries a frequency cap, THE CAP DECIDES; the show-once
            // default applies only to campaigns that specify nothing.
            let eligibleCampaigns = activeCampaigns
                .filter { $0.frequencyCap != nil || !displayedCampaigns.contains($0.id) }
                .filter { matches($0) }
                .filter { isEligibleForDisplayLocked($0) }
                .sorted { $0.priority > $1.priority }

            guard let campaign = eligibleCampaigns.first else {
                return nil
            }

            // Claim the display slot before releasing the lock. The slot only:
            // the frequency budget and the show-once record are spent when
            // the message is DISPLAYED (SDK contract 17), not here. Spending
            // them at the claim counted a message handed to a host that never
            // drew it, and one whose display delay was cut short by a reset.
            isDisplaying = true
            slotCampaignId = campaign.id
            lastDisplayTime = Date()
            claimEpoch = displayEpoch
            return (campaign, generation)
        }

        guard let claimed else {
            logger.debug("No eligible campaigns to display")
            return
        }
        let campaign = claimed.campaign
        let claimGeneration = claimed.generation

        logger.info("Displaying campaign: \(campaign.name) (\(campaign.type.rawValue))")

        // RENDER FIRST, then report. An impression means the view was actually
        // put on screen (or handed to the host that draws it).
        let outcome = await presentCampaign(campaign, generation: claimGeneration, displayEpoch: claimEpoch)
        await finishPresentation(outcome, campaign: campaign, generation: claimGeneration)
    }

    /// What follows a presentation attempt, whichever route made it.
    private func finishPresentation(_ outcome: PresentOutcome, campaign: InAppCampaign, generation claimGeneration: Int) async {
        switch outcome {
        case .presentedBySDK(let shown):
            // The SDK drew it, so the SDK reports it - and spends the budget -
            // but only once it COUNTS: on screen for IN_APP_DISPLAY_DWELL_MS
            // while the app stayed active, or clicked / dismissed sooner. A
            // message gone before that (the app left, a reset) reports nothing
            // and spends nothing, so it can show again. Reporting at draw time
            // counted messages that flashed during a screen change and used up
            // the cap (prod, 2026-11-02/03).
            withState {
                sdkDrawn[shown.id] = DrawnMessage(campaign: shown, counted: false)
                removedUnseen.remove(shown.id)
            }
            startDwell()

        case .handedToHost:
            // The HOST reports `displayed` through trackInAppImpression, and
            // that report is what spends the budget. The SDK used to send its
            // own as well, so every host-rendered message counted twice.
            break

        case .heldForHandler:
            // Parked for the host renderer the app said it will set
            // (holdInAppMessagesForHandler). It keeps the slot; nothing is
            // spent until the host reports it, or the SDK draws it after a
            // clear.
            break

        case .notShown:
            // Release the slot, so a failed render does not lock in-app
            // messaging up. Nothing else to undo: nothing was spent.
            //
            // The release is here, once, for EVERY way presentation can fail.
            // The re-check branch (`reevaluateBeforeDisplay`) used to have
            // none, and one "no longer eligible" answer left `isDisplaying`
            // set for the rest of the process.
            //
            // ONLY if the slot is still this claim's. A message whose display
            // delay was cut short by reset() wakes up AFTER the next user's
            // message took the slot; releasing it then let a third message
            // stack on top of that one.
            withState { releaseSlotLocked(campaignId: campaign.id, generation: claimGeneration) }
        }
    }

    /// Spend the frequency budget and the show-once record for a message that
    /// was actually displayed. Caller MUST hold `stateLock`.
    private func recordDisplayedLocked(campaignId: String) {
        displayedCampaigns.insert(campaignId)
        recordImpressionLocked(campaignId: campaignId)
    }

    /// Free the display slot if `campaignId` (claimed in `generation`) still
    /// holds it. Caller MUST hold `stateLock`.
    private func releaseSlotLocked(campaignId: String, generation claimGeneration: Int) {
        guard generation == claimGeneration, slotCampaignId == campaignId else { return }
        isDisplaying = false
        slotCampaignId = nil
    }

    /**
     Does this campaign display on SYNC, or is it waiting for something?

     Displays on sync: no triggers at all (the historical default), or an
     `immediate` trigger. Anything waiting on an event, an attribute threshold
     or a push tap must not. Unknown trigger types WAIT rather than display.
     */
    static func displaysOnSync(_ campaign: InAppCampaign) -> Bool {
        guard let triggers = campaign.triggers, !triggers.isEmpty else { return true }
        return triggers.contains { $0.type == "immediate" }
    }

    /// Check if campaign is eligible for display based on frequency cap.
    /// Reads `campaignImpressions`; the caller MUST already hold `stateLock`.
    private func isEligibleForDisplayLocked(_ campaign: InAppCampaign) -> Bool {
        guard let frequencyCap = campaign.frequencyCap else {
            return true // No frequency cap
        }

        let impressions = campaignImpressions[campaign.id] ?? []

        // nil window = ALL TIME ('once' / 'lifetime' / 'session').
        let recentImpressions: [Date]
        if let windowSeconds = Self.parseTimeWindow(frequencyCap.timeWindow) {
            let cutoffTime = Date().addingTimeInterval(-windowSeconds)
            recentImpressions = impressions.filter { $0 > cutoffTime }
        } else {
            recentImpressions = impressions
        }

        // nil max = UNLIMITED.
        if let maxImpressions = frequencyCap.maxImpressions,
           recentImpressions.count >= maxImpressions {
            logger.debug("Campaign \(campaign.id) has reached frequency cap")
            return false
        }

        if let minDelay = frequencyCap.minDelayBetweenImpressions,
           let lastImpression = impressions.last {
            let timeSinceLastImpression = Date().timeIntervalSince(lastImpression)
            if timeSinceLastImpression < TimeInterval(minDelay) {
                logger.debug("Campaign \(campaign.id) min delay not met")
                return false
            }
        }

        return true
    }

    /**
     Seconds in a frequency-cap window, or `nil` for ALL TIME.

     The vocabulary is shared with the backend and the other SDKs - see
     backend `common/in-app-frequency-window.ts`. `min` is minutes and `m` is
     months, checked longest-first: "30min" ends with "m" too.
     */
    static func parseTimeWindow(_ timeWindow: String) -> TimeInterval? {
        let w = timeWindow.trimmingCharacters(in: .whitespaces).lowercased()

        switch w {
        case "once", "lifetime", "session":
            // 'session' is all-time here on purpose: counting MORE impressions
            // caps harder, the safe direction for a control against over-messaging.
            return nil
        case "day": return 86400
        case "week": return 604800
        case "month": return 2_592_000
        default: break
        }

        // Longest suffix first. "min" before "m", "mo" before "m".
        let units: [(String, TimeInterval)] = [
            ("min", 60),
            ("mo", 2_592_000),
            ("h", 3600),
            ("d", 86400),
            ("w", 604800),
            ("m", 2_592_000),
        ]
        for (suffix, seconds) in units where w.hasSuffix(suffix) {
            let numeric = String(w.dropLast(suffix.count))
            // Clamped: a server-supplied "9999999999999999d" must not trap.
            guard let parsed = Double(numeric), parsed > 0 else { break }
            return min(parsed, 3_650_000) * seconds
        }

        // Unparseable. One day, matching the backend.
        return 86400
    }

    // MARK: - Campaign Display

    enum PresentOutcome {
        case presentedBySDK(InAppCampaign)
        case handedToHost
        case heldForHandler
        case notShown
    }

    /**
     Fetch a re-check campaign's content, re-verifying eligibility server-side.

     Returns nil when the user no longer qualifies OR the request fails. Both
     mean SHOW NOTHING, including offline.
     */
    private func resolveForDisplay(_ campaign: InAppCampaign) async -> InAppCampaign? {
        let epoch = withState { syncEpoch }
        do {
            let request = ResolveRequest(
                userId: identityManager.getUserId() ?? "",
                anonymousId: identityManager.getAnonymousId(),
                sessionId: sessionManager.getSessionId(),
                campaignId: campaign.id,
                attributes: identityManager.getUserAttributes(),
                pendingAttributes: identityManager.pending.pendingAttributes()
            )
            let response = try await networkClient.resolveInAppCampaign(request)
            // Asked for the previous user: their answer is not this one's.
            guard withState({ syncEpoch == epoch }) else {
                logger.debug("Discarding a re-check answer that started before a reset, identify or consent change")
                return nil
            }
            guard response.eligible, let resolved = response.campaign else {
                logger.info("Campaign \(campaign.id) not displayed: re-check said no")
                return nil
            }
            return resolved
        } catch {
            logger.warn("Re-check failed for \(campaign.id); not displaying: \(error.localizedDescription)")
            return nil
        }
    }

    /// Builds and shows the message view, so it MUST run on the main actor.
    /// The display slot has already been claimed by `displayFirstEligible`,
    /// which also releases it for every `.notShown` - nothing here touches it.
    @MainActor
    private func presentCampaign(_ campaign: InAppCampaign, generation claimGeneration: Int, displayEpoch claimEpoch: Int) async -> PresentOutcome {
        // Re-check mode: this campaign arrived WITHOUT content. Ask the server.
        var campaign = campaign
        if campaign.reevaluateBeforeDisplay == true {
            guard let resolved = await resolveForDisplay(campaign) else { return .notShown }
            campaign = resolved
        }
        rememberFormToken(of: campaign)

        // HTML runs in this SDK's web view only when the integration opted in.
        // THE FLAG IS ABOUT THIS SDK'S WEB VIEW, so it applies only when THIS
        // SDK is going to draw: with a host renderer set - or one on its way
        // (holdInAppMessagesForHandler) - the host decides what it can draw
        // (and declared it in hostCapabilities). Android passes the flag into
        // its presenter and never gates the handoff; this matches. Checked
        // here, before the display delay, and again by drawWithSDK.
        let sdkWillDraw = withState { onMessageReadyHandler == nil && !holdingForHandler }
        if sdkWillDraw, !sdkMayDraw(campaign) {
            return .notShown
        }

        // Display delay, in SECONDS: applied after every eligibility gate and
        // before the presenter, so nothing is on screen during it.
        if let delaySeconds = campaign.delay, delaySeconds > 0 {
            logger.debug("Campaign \(campaign.id) waits \(delaySeconds)s before display")
            try? await Task.sleep(nanoseconds: Self.nanoseconds(seconds: Double(delaySeconds)))

            // The app may have reset (logout) while we waited; showing the
            // previous user's message to the next one is the failure to avoid.
            let stillCurrent = withState { generation == claimGeneration }
            guard !Task.isCancelled, stillCurrent else {
                return .notShown
            }
        }

        // Shown only while it may be (contract v4, 43): not after an
        // opt-out, a consent change or an identify() since the claim, and
        // not while consent is pending or denied. Returning .notShown frees
        // the slot.
        guard canSync(), withState({ displayEpoch == claimEpoch }) else {
            logger.debug("Campaign \(campaign.id) not shown: identity, opt-out or consent changed, or sending is not allowed")
            return .notShown
        }

        // Who draws it, decided in ONE locked read: a host callback wins (the
        // SDK must not also draw the message); with none set yet and the app
        // having said it will set one (holdInAppMessagesForHandler), the
        // message is parked for it; otherwise the SDK draws. The callback is
        // read HERE rather than before the display delay, so one set during
        // the delay is honoured.
        enum Route { case host((InAppCampaign) -> Void), hold, sdk }
        // Read outside the state lock (IdentityManager has its own).
        let heldAnonymousId = identityManager.getAnonymousId()
        let heldUserId = identityManager.getUserId()
        let route: Route = withState {
            if let handler = onMessageReadyHandler { return .host(handler) }
            if holdingForHandler {
                heldForHandler = HeldForHandler(
                    campaign: campaign, generation: claimGeneration, epoch: claimEpoch,
                    anonymousId: heldAnonymousId, userId: heldUserId, heldAt: Date()
                )
                return .hold
            }
            return .sdk
        }
        switch route {
        case .host(let handler):
            return handOffToHost(campaign, handler: handler, generation: claimGeneration)
        case .hold:
            logger.info("Holding in-app message \(campaign.id) until your app sets its in-app callback (holdInAppMessagesForHandler)")
            return .heldForHandler
        case .sdk:
            // Only onto a settled screen: app active, the top view controller
            // in a window and not mid-presentation, dismissal or push/pop.
            guard await waitForStableHost(campaign, generation: claimGeneration, displayEpoch: claimEpoch) else {
                return .notShown
            }
            // A host renderer set while we waited wins.
            if let handler = withState({ onMessageReadyHandler }) {
                return handOffToHost(campaign, handler: handler, generation: claimGeneration)
            }
            return drawWithSDK(campaign)
        }
    }

    /// Wait (bounded) for a settled screen. False when it never settled -
    /// nothing drawn, nothing spent, and the campaign is retried when the app
    /// next becomes active - or when the person or decision changed meanwhile.
    @MainActor
    private func waitForStableHost(_ campaign: InAppCampaign, generation claimGeneration: Int, displayEpoch claimEpoch: Int) async -> Bool {
        let deadline = Date().addingTimeInterval(hostStableTimeoutSeconds)
        while !hostIsStable() {
            guard Date() < deadline else {
                logger.info("Campaign \(campaign.id) not shown: the screen did not settle (app inactive or mid-transition). Nothing counted; it stays eligible.")
                // Nothing was displayed, so the gap between messages does not
                // start: the retry must not be refused as "too soon".
                withState {
                    deferredForStability = campaign.id
                    lastDisplayTime = nil
                }
                return false
            }
            try? await Task.sleep(nanoseconds: Self.nanoseconds(seconds: hostStablePollSeconds))
            let current = withState { generation == claimGeneration && displayEpoch == claimEpoch }
            guard !Task.isCancelled, current, canSync() else { return false }
        }
        return true
    }

    @MainActor
    private func hostIsStable() -> Bool {
        if let override = hostStableOverrideForTesting { return override() }
        // No window at all: nothing to wait for - drawWithSDK refuses at once,
        // as it always has, rather than after the settle timeout.
        guard let window = Self.currentWindow() else { return true }
        return Self.hostIsStable(window: window, appActive: appIsActive())
    }

    @MainActor
    private func appIsActive() -> Bool {
        if let override = appActiveOverrideForTesting { return override() }
        return UIApplication.shared.applicationState == .active
    }

    /**
     Is the screen settled enough to put a message on? The app is active, the
     window is visible, and the top view controller is in that window and not
     being presented, dismissed, pushed or popped. A message drawn during a
     transition is the one the person never sees: the screen it sat on is
     going away.
     */
    @MainActor
    static func hostIsStable(window: UIWindow?, appActive: Bool) -> Bool {
        guard appActive, let window, !window.isHidden else { return false }
        guard let top = topViewController(from: window.rootViewController) else { return true }
        guard top.viewIfLoaded?.window != nil else { return false }
        if top.isBeingPresented || top.isBeingDismissed || top.isMovingToParent || top.isMovingFromParent {
            return false
        }
        return top.transitionCoordinator == nil
    }

    @MainActor
    static func topViewController(from root: UIViewController?) -> UIViewController? {
        var current = root
        while let vc = current {
            if let presented = vc.presentedViewController {
                current = presented
            } else if let nav = vc as? UINavigationController, let visible = nav.visibleViewController ?? nav.topViewController {
                if visible === nav { return nav }
                current = visible
            } else if let tabs = vc as? UITabBarController, let selected = tabs.selectedViewController {
                current = selected
            } else {
                return vc
            }
        }
        return nil
    }

    /// The window the user is actually LOOKING AT. A React Native app has
    /// several UIWindows, and `.first` frequently returns one that is not on
    /// screen (2026-08-12).
    @MainActor
    static func currentWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.windows.first { $0.isKeyWindow }
            ?? scene?.windows.first { !$0.isHidden && $0.alpha > 0 }
            ?? scene?.windows.first
    }

    // MARK: - Display dwell

    /// Start (or restart) the dwell for every drawn message not yet counted.
    private func startDwell() {
        let (token, pending, seconds) = withState { () -> (Int, Bool, TimeInterval) in
            dwellToken += 1
            return (dwellToken, sdkDrawn.values.contains { !$0.counted }, displayDwellSeconds)
        }
        guard pending else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.nanoseconds(seconds: seconds))
            await self?.dwellElapsed(token: token)
        }
    }

    @MainActor
    private func dwellElapsed(token: Int) async {
        guard withState({ dwellToken == token }) else { return }
        // Still active and still up for the whole dwell. If not, nothing
        // counts; coming back to the app restarts the dwell.
        guard appIsActive(), messageIsOnScreen() else {
            logger.debug("In-app dwell ended without the message on screen; not counted")
            return
        }
        let uncounted = withState { sdkDrawn.filter { !$0.value.counted }.map(\.key) }
        for id in uncounted {
            await countAsDisplayed(id)
        }
    }

    @MainActor
    private func messageIsOnScreen() -> Bool {
        if let override = messageOnScreenOverrideForTesting { return override() }
        guard let window = drawnWindow else { return false }
        return !window.isHidden && window.windowScene?.activationState == .foregroundActive
    }

    /// The message counts as displayed: spend the budget and the show-once
    /// record, report `displayed`, fire onMessageDisplay. Once per drawing;
    /// a no-op for a message that already counted or is not the SDK's.
    private func countAsDisplayed(_ campaignId: String) async {
        let shown: InAppCampaign? = withState {
            guard var drawn = sdkDrawn[campaignId], !drawn.counted else { return nil }
            drawn.counted = true
            sdkDrawn[campaignId] = drawn
            recordDisplayedLocked(campaignId: campaignId)
            return drawn.campaign
        }
        guard let shown else { return }
        await trackImpression(campaignId: campaignId, kind: .display)
        fireCallback { $0.onMessageDisplay?(shown) }
    }

    /// The person acted on a message the SDK drew (a form submit): if it
    /// has not counted yet, it counts now. A no-op for any other message.
    func noteInteraction(campaignId: String) async {
        await countAsDisplayed(campaignId)
    }

    /// Drawn messages that have not counted are forgotten: the person they
    /// were drawn for, or the decision to show them, changed. Their dismissal
    /// reports nothing. Caller MUST hold `stateLock`.
    private func dropUncountedLocked() {
        dwellToken += 1
        for (id, drawn) in sdkDrawn where !drawn.counted {
            sdkDrawn[id] = nil
            removedUnseen.insert(id)
        }
    }

    /// Hand `campaign` to the host renderer. Bookkeeping BEFORE host code runs
    /// (SDK contract 34): whatever the host's callback does, the slot is
    /// released by the fallback.
    @MainActor
    private func handOffToHost(_ campaign: InAppCampaign, handler: (InAppCampaign) -> Void, generation claimGeneration: Int) -> PresentOutcome {
        let holdToken: Int = withState {
            hostHeldCampaignId = campaign.id
            hostReportedDisplayed = false
            hostHoldToken += 1
            return hostHoldToken
        }
        scheduleHostReleaseFallback(campaignId: campaign.id, generation: claimGeneration, holdToken: holdToken)
        handler(campaign)
        return .handedToHost
    }

    /// The HTML gate for the SDK's OWN renderer; logs when it refuses.
    private func sdkMayDraw(_ campaign: InAppCampaign) -> Bool {
        var isHtml = true
        if case .native = campaign.content { isHtml = false }
        if isHtml && !allowHtmlJsInAppMessages {
            logger.warn(
                "Campaign \(campaign.id) is an HTML in-app message, but "
                    + "InAppConfig.allowHtmlJsInAppMessages is false and no host "
                    + "renderer is set - not displaying it."
            )
            return false
        }
        return true
    }

    /// Draw `campaign` with the SDK's own renderer (JoryioUI).
    @MainActor
    private func drawWithSDK(_ campaign: InAppCampaign) -> PresentOutcome {
        guard sdkMayDraw(campaign) else { return .notShown }

        if let draw = drawOverrideForTesting {
            return draw(campaign) ? .presentedBySDK(campaign) : .notShown
        }

        // Only the SDK's own renderer needs a window.
        guard let window = Self.currentWindow() else {
            logger.error("No window available to display campaign")
            return .notShown
        }

        guard let presenter = Joryio.shared.inAppPresenter else {
            logger.debug("No in-app presenter (JoryioUI not linked); not displaying \(campaign.id)")
            return .notShown
        }

        // Trust the presenter's answer rather than assuming success.
        guard presenter.present(campaign: campaign, in: window, delegate: self) else {
            logger.warn("Campaign \(campaign.id) has no renderable content; skipping")
            return .notShown
        }

        withState { drawnWindow = window }
        return .presentedBySDK(campaign)
    }

    /// A host that never reports must not lock in-app messaging up for the
    /// rest of the process. 30 seconds is longer than any render takes and
    /// shorter than the next foreground sync. Seconds; tests shorten it.
    static var hostReportTimeoutSeconds: Double = 30
    /// A host that reported `displayed` and never `dismissed` (it reported
    /// only `clicked`, or forgot) holds the slot at most this long - the
    /// same 5 minutes as Android's per-campaign claim (SDK contract v5, 57).
    /// It used to hold it for the rest of the process: no other in-app
    /// message of any campaign was shown until the app restarted.
    static var hostDisplayedTimeoutSeconds: Double = 300

    private func scheduleHostReleaseFallback(campaignId: String, generation claimGeneration: Int, holdToken: Int) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, Self.hostReportTimeoutSeconds) * 1_000_000_000))
            guard let self else { return }
            enum Outcome { case released, displayed, gone }
            let outcome: Outcome = self.withState {
                guard self.generation == claimGeneration, self.hostHoldToken == holdToken,
                      self.hostHeldCampaignId == campaignId else { return .gone }
                // Reported `displayed`: the message is on screen, and holds the
                // slot until `dismissed` - up to the longer bound below.
                if self.hostReportedDisplayed { return .displayed }
                self.hostHeldCampaignId = nil
                self.releaseSlotLocked(campaignId: campaignId, generation: claimGeneration)
                return .released
            }
            switch outcome {
            case .gone:
                return
            case .released:
                self.logger.warn(
                    "In-app message \(campaignId) was handed to your callback and never reported as "
                        + "displayed or dismissed; releasing the display slot. Call "
                        + "trackInAppImpression(campaignId:action:) with \"displayed\" and \"dismissed\"."
                )
            case .displayed:
                let remaining = max(0, Self.hostDisplayedTimeoutSeconds - Self.hostReportTimeoutSeconds)
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                let released: Bool = self.withState {
                    guard self.generation == claimGeneration, self.hostHoldToken == holdToken,
                          self.hostHeldCampaignId == campaignId else { return false }
                    self.hostHeldCampaignId = nil
                    self.hostReportedDisplayed = false
                    self.releaseSlotLocked(campaignId: campaignId, generation: claimGeneration)
                    return true
                }
                if released {
                    self.logger.warn(
                        "In-app message \(campaignId) was reported displayed and never dismissed; releasing "
                            + "the display slot after \(Int(Self.hostDisplayedTimeoutSeconds))s. Report \"dismissed\" "
                            + "whenever the message leaves the screen, including after a click."
                    )
                }
            }
        }
    }

    // MARK: - Host-rendered display

    /// Set by Joryio.setInAppMessageCallback. When present, the host app draws
    /// the message and the SDK does not.
    var onMessageReady: ((InAppCampaign) -> Void)? {
        get { withState { onMessageReadyHandler } }
        set { withState { onMessageReadyHandler = newValue } }
    }
    private var onMessageReadyHandler: ((InAppCampaign) -> Void)?

    /// What the HOST can render, when the host renders instead of this SDK.
    /// Nil means nobody has said, and the SDK keeps describing its own
    /// renderer - correct while the SDK is the one drawing. Matches Android.
    var hostCapabilities: [String]? {
        get { withState { _hostCapabilities } }
        set { withState { _hostCapabilities = newValue } }
    }
    private var _hostCapabilities: [String]?

    /// ISO-8601 UTC with milliseconds - the format the web SDK sends and the
    /// backend canonicalises to (SDK contract 7: UTC with a real `Z`).
    /// A server-sent wait as nanoseconds, clamped to one day: a huge value
    /// overflowed the conversion and crashed the app (scan 5, N3).
    static func nanoseconds(seconds: Double) -> UInt64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return UInt64(min(seconds, 86_400) * 1_000_000_000)
    }

    static func isoTimestamp() -> String { WireJSON.timestamp() }

    /// What a host reports, mapped onto the backend's vocabulary
    /// (backend `common/events/in-app-action-vocabulary.ts`). The same
    /// synonyms the server accepts; anything else is a client bug.
    static func impressionKind(for action: String) -> ImpressionKind? {
        switch action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "displayed", "display", "impression", "shown", "viewed": return .display
        case "clicked", "click", "cta_click", "link_click", "button_click", "tapped": return .click
        case "dismissed", "dismiss", "closed": return .dismiss
        case "converted", "convert", "conversion": return .convert
        default: return nil
        }
    }

    /// The host stops rendering: the SDK's own renderer takes over again, and
    /// a message the host held no longer occupies the display slot.
    func clearHostRenderer() {
        let parked = withState { () -> HeldForHandler? in
            onMessageReadyHandler = nil
            _hostCapabilities = nil
            if let held = hostHeldCampaignId {
                hostHeldCampaignId = nil
                hostReportedDisplayed = false
                releaseSlotLocked(campaignId: held, generation: generation)
            }
            // The app said it is not drawing: the hold ends, and a message
            // parked for a callback is drawn by the SDK instead of lost.
            holdingForHandler = false
            defer { heldForHandler = nil }
            return heldForHandler
        }
        if let parked {
            Task { @MainActor [weak self] in await self?.releaseParked(parked, toHost: nil) }
        }
    }

    /// Install the host renderer (Joryio.setInAppMessageCallback). Ends the
    /// hold: a message parked for this renderer is handed to it now.
    func setHostRenderer(_ handler: @escaping (InAppCampaign) -> Void, capabilities: [String]?) {
        let parked = withState { () -> HeldForHandler? in
            onMessageReadyHandler = handler
            _hostCapabilities = capabilities
            holdingForHandler = false
            defer { heldForHandler = nil }
            return heldForHandler
        }
        if let parked {
            logger.info("Handing held in-app message \(parked.campaign.id) to your callback")
            Task { @MainActor [weak self] in await self?.releaseParked(parked, toHost: handler) }
        }
    }

    /// A parked message leaves the hold: to the host renderer when one was
    /// set, otherwise drawn by the SDK. Not shown at all - and its slot freed -
    /// when the person, a decision or sending changed while it waited.
    @MainActor
    private func releaseParked(
        _ parked: HeldForHandler,
        toHost handler: ((InAppCampaign) -> Void)?
    ) async {
        let current = withState {
            generation == parked.generation && displayEpoch == parked.epoch
                && slotCampaignId == parked.campaign.id
        }
        // Chosen for this same person, and not stale: never handed to, or
        // drawn for, someone else.
        let samePerson = identityManager.getAnonymousId() == parked.anonymousId
            && identityManager.getUserId() == parked.userId
        let fresh = Date().timeIntervalSince(parked.heldAt) < Self.hostDisplayedTimeoutSeconds
        guard current, samePerson, fresh, canSync() else {
            logger.debug("Dropping held in-app message \(parked.campaign.id): chosen for another identity or decision, or expired")
            withState { releaseSlotLocked(campaignId: parked.campaign.id, generation: parked.generation) }
            return
        }
        let outcome: PresentOutcome
        if let handler {
            outcome = handOffToHost(parked.campaign, handler: handler, generation: parked.generation)
        } else if await waitForStableHost(parked.campaign, generation: parked.generation, displayEpoch: parked.epoch) {
            outcome = drawWithSDK(parked.campaign)
        } else {
            outcome = .notShown
        }
        await finishPresentation(outcome, campaign: parked.campaign, generation: parked.generation)
    }

    /// Diagnostics for tests: the id parked by holdInAppMessagesForHandler.
    var heldForHandlerIdForTesting: String? { withState { heldForHandler?.campaign.id } }

    /// Public entry point for a host that rendered the message itself.
    /// - Parameter elementId: which button or link, for a click.
    func trackHostImpression(campaignId: String, action: String, elementId: String? = nil) {
        guard let kind = Self.impressionKind(for: action) else {
            logger.error(
                "trackInAppImpression: unknown action '\(action)'. Use \"displayed\", \"clicked\", "
                    + "\"dismissed\" or \"converted\" - the server records nothing else."
            )
            return
        }
        // `displayed` spends the budget (contract 17); only `dismissed` frees
        // the slot - a message still on screen holds it (v4 43, scan 4 M6;
        // Android too), even while sending is blocked.
        if kind == .display || kind == .dismiss {
            withState {
                if kind == .display { recordDisplayedLocked(campaignId: campaignId) }
                if kind == .display, hostHeldCampaignId == campaignId { hostReportedDisplayed = true }
                if kind == .dismiss, hostHeldCampaignId == campaignId {
                    hostHeldCampaignId = nil
                    hostReportedDisplayed = false
                    releaseSlotLocked(campaignId: campaignId, generation: generation)
                }
            }
        }
        Task {
            // A conversion (or click) reported for a message the SDK drew -
            // e.g. `logConversion` from its web view - before the dwell means
            // the person saw it: `displayed` first. A no-op otherwise.
            if kind != .display { await countAsDisplayed(campaignId) }
            await trackImpression(campaignId: campaignId, kind: kind, elementId: elementId)
        }
    }

    // MARK: - Impression Tracking

    enum ImpressionKind {
        case display, click, dismiss, convert

        /// The canonical spelling the backend prefers - one per meaning.
        var wireAction: String {
            switch self {
            case .display: return "displayed"
            case .click: return "clicked"
            case .dismiss: return "dismissed"
            case .convert: return "converted"
            }
        }
    }

    /// Track an impression to the backend.
    ///
    /// `action` is ALWAYS a vocabulary word. A click used to send the click's
    /// NAME as the action (`buy_now`, a `data-action` value), which the server
    /// refuses as `unknown_action` - so no in-app click from iOS was ever
    /// recorded. The name now rides in `elementId` (SDK contract 9).
    private func trackImpression(campaignId: String, kind: ImpressionKind, elementId: String? = nil) async {
        guard canSync() else {
            logger.debug("In-app \(kind.wireAction) not reported: opted out or consent not granted")
            return
        }
        let sessionId = sessionManager.getSessionId()

        // Echo the delivery token the server issued for this message.
        let deliveryToken = withState { activeCampaigns.first { $0.id == campaignId }?.deliveryToken }

        let nowIso = Self.isoTimestamp()
        let request = TrackImpressionRequest(
            campaignId: campaignId,
            userId: identityManager.getUserId() ?? "",
            anonymousId: identityManager.getAnonymousId(),
            sessionId: sessionId,
            action: kind.wireAction,
            displayedAt: kind == .display ? nowIso : nil,
            clicked: kind == .click ? true : nil,
            clickedAt: kind == .click ? nowIso : nil,
            dismissedAt: kind == .dismiss ? nowIso : nil,
            converted: kind == .convert ? true : nil,
            convertedAt: kind == .convert ? nowIso : nil,
            deliveryToken: deliveryToken,
            elementId: kind == .click ? Self.normalizedElementId(elementId) : nil
        )

        do {
            try await networkClient.trackImpression(request)
            logger.debug("Tracked \(kind.wireAction) for campaign \(campaignId)")
        } catch {
            logger.error("Failed to track impression: \(error.localizedDescription)")
        }
    }

    /// The backend bounds `elementId` at 128 characters; a generic name says
    /// nothing about WHICH element, so it is not sent.
    static func normalizedElementId(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if ["click", "clicked", "button", "link", "cta_click", "link_click", "button_click"].contains(raw.lowercased()) {
            return nil
        }
        return String(raw.prefix(128))
    }

    /// Build the request a click sends - exposed for tests, which assert the
    /// wire shape without a server.
    static func clickRequest(campaignId: String, elementId: String?, sessionId: String, anonymousId: String) -> TrackImpressionRequest {
        TrackImpressionRequest(
            campaignId: campaignId,
            userId: "",
            anonymousId: anonymousId,
            sessionId: sessionId,
            action: ImpressionKind.click.wireAction,
            clicked: true,
            clickedAt: isoTimestamp(),
            elementId: normalizedElementId(elementId)
        )
    }

    /// Record impression locally for frequency capping.
    /// Mutates `campaignImpressions`; the caller MUST already hold `stateLock`.
    private func recordImpressionLocked(campaignId: String) {
        var impressions = campaignImpressions[campaignId] ?? []
        impressions.append(Date())

        // Keep only last 100 impressions per campaign
        if impressions.count > 100 {
            impressions = Array(impressions.suffix(100))
        }

        campaignImpressions[campaignId] = impressions
        saveImpressionData()
    }

    private func fireCallback(_ body: @escaping (InAppCallbacks) -> Void) {
        let callbacks = self.callbacks
        DispatchQueue.main.async { body(callbacks) }
    }

    private func campaign(withId id: String) -> InAppCampaign? {
        withState { activeCampaigns.first { $0.id == id } }
    }

    /// Keep the form token of a campaign being presented (a re-check
    /// campaign's comes from the display-time resolve).
    func rememberFormToken(of campaign: InAppCampaign) {
        let id = campaign.id
        if let delivery = campaign.deliveryToken { withState { presentedDeliveryTokens[id] = delivery } }
        guard let token = campaign.formToken else { return }
        withState { presentedFormTokens[id] = token }
    }

    /// The delivery token the server served with this campaign, for a game
    /// block's play (BACKLOG D586): the presented copy first, else the synced one.
    func deliveryToken(forCampaignId id: String) -> String? {
        withState { presentedDeliveryTokens[id] ?? activeCampaigns.first { $0.id == id }?.deliveryToken }
    }

    /// The form token the server served with this campaign, for the form
    /// submit: the presented copy first, else the synced one.
    func formToken(forCampaignId id: String) -> String? {
        withState { presentedFormTokens[id] ?? activeCampaigns.first { $0.id == id }?.formToken }
    }

    // MARK: - Persistence

    private func loadCachedData() {
        // Load cached campaigns
        let cached = storage.getCachedCampaignsSafe()
        var impressions: [String: [Date]] = [:]
        var displayed: Set<String> = []

        if let data = UserDefaults.standard.data(forKey: "jry_campaign_impressions"),
           let decoded = try? JSONDecoder().decode([String: [Date]].self, from: data) {
            impressions = decoded
        }

        if let data = UserDefaults.standard.data(forKey: "jry_displayed_campaigns"),
           let decoded = try? JSONDecoder().decode(Set<String>.self, from: data) {
            displayed = decoded
        }

        withState {
            activeCampaigns = cached
            campaignImpressions = impressions
            displayedCampaigns = displayed
        }
        logger.debug("Loaded \(cached.count) cached campaigns")
    }

    /// Caller MUST hold `stateLock`.
    private func saveImpressionData() {
        if let encoded = try? JSONEncoder().encode(campaignImpressions) {
            UserDefaults.standard.set(encoded, forKey: "jry_campaign_impressions")
        }

        if let encoded = try? JSONEncoder().encode(displayedCampaigns) {
            UserDefaults.standard.set(encoded, forKey: "jry_displayed_campaigns")
        }
    }

    // MARK: - Public API

    /// Trigger campaign evaluation manually
    func evaluateCampaigns() async {
        await evaluateAndDisplay()
    }

    /// Clear all displayed campaigns (for testing)
    func resetDisplayedCampaigns() {
        withState {
            displayedCampaigns.removeAll()
            saveImpressionData()
        }
        logger.debug("Reset displayed campaigns")
    }

    /// Clear all in-app state on identity reset/logout so the next user never
    /// sees the previous user's displayed campaigns or impression history -
    /// and cancel anything waiting (a display delay, a follow-up evaluation).
    func clear() {
        withState {
            generation += 1
            syncEpoch += 1
            displayEpoch += 1
            hostReportedDisplayed = false
            dropUncountedLocked()
            deferredForStability = nil
            displayedCampaigns.removeAll()
            campaignImpressions.removeAll()
            activeCampaigns.removeAll()
            // reset() / wipeData(): the served form tokens belong to the
            // visitor that is going away. NOT on identify (invalidate): the
            // anonymousId stays, and every SDK keeps the token there.
            presentedFormTokens.removeAll()
            presentedDeliveryTokens.removeAll()
            isDisplaying = false
            slotCampaignId = nil
            hostHeldCampaignId = nil
            // A parked message was the previous person's. The hold itself
            // stays: the app has still not set its callback.
            heldForHandler = nil
            lastDisplayTime = nil
            lastSyncTime = nil
            watchedAttributes = []
            saveImpressionData()
        }
        do {
            try storage.clearCampaignCache()
        } catch {
            logger.debug("Could not clear the campaign cache: \(error.localizedDescription)")
        }
        logger.debug("Cleared in-app messaging state")
    }

    /// Diagnostics for tests: whether an SDK-drawn message has counted as displayed (nil: not drawn).
    func countedForTesting(_ campaignId: String) -> Bool? {
        withState { sdkDrawn[campaignId]?.counted }
    }

    /// Diagnostics for tests: whether the single display slot is held.
    var isDisplayingForTesting: Bool { withState { isDisplaying } }

    /// Diagnostics for tests: displays recorded against the frequency budget.
    func impressionCountForTesting(_ campaignId: String) -> Int {
        withState { campaignImpressions[campaignId]?.count ?? 0 }
    }

    /// Test seam: the gap between different campaigns.
    func setMinimumGapForTesting(_ seconds: TimeInterval) {
        withState { minDelayBetweenMessages = seconds }
    }

    /// Diagnostics for tests: the campaigns this device holds.
    var activeCampaignIdsForTesting: [String] { withState { activeCampaigns.map(\.id) } }

    /// Test seam: replace the campaigns without a server.
    func setActiveCampaignsForTesting(_ campaigns: [InAppCampaign]) {
        withState { activeCampaigns = campaigns }
    }
}

/// The host-app callbacks from `InAppConfig`, carried as one value.
struct InAppCallbacks {
    var onMessageDisplay: ((InAppMessage) -> Void)?
    var onMessageClick: ((InAppMessage, String) -> Void)?
    var onMessageDismiss: ((InAppMessage) -> Void)?
}

// MARK: - Message View Delegate

extension InAppMessagingManager: InAppMessageViewDelegate {
    func messageViewDidAppear(_ campaignId: String) {
        logger.debug("Message appeared: \(campaignId)")
    }

    func messageViewDidDismiss(_ campaignId: String) {
        logger.debug("Message dismissed: \(campaignId)")
        let (gap, currentGeneration, dropped) = withState { () -> (TimeInterval, Int, Bool) in
            // Only the message holding the slot frees it: a view left over
            // from before a reset() must not free the next user's message.
            releaseSlotLocked(campaignId: campaignId, generation: generation)
            return (minDelayBetweenMessages, generation, removedUnseen.remove(campaignId) != nil)
        }
        if !dropped, let campaign = campaign(withId: campaignId) {
            fireCallback { $0.onMessageDismiss?(campaign) }
        }

        Task { [weak self] in
            guard let self else { return }
            if dropped {
                // Dropped before it counted (reset, identity or consent
                // change): it never counted as seen, so nothing is reported.
                self.logger.debug("Dismissal of \(campaignId) not reported: it never counted as displayed")
            } else {
                // A dismiss before the dwell means the person saw it:
                // `displayed` first, then `dismissed`.
                await self.countAsDisplayed(campaignId)
                self.withState { self.sdkDrawn[campaignId] = nil }
                await self.trackImpression(campaignId: campaignId, kind: .dismiss)
            }
            // Evaluate the next campaign after the configured gap - unless a
            // reset happened meanwhile.
            try? await Task.sleep(nanoseconds: Self.nanoseconds(seconds: gap))
            guard self.withState({ self.generation == currentGeneration }) else { return }
            await self.evaluateAndDisplay()
        }
    }

    func messageViewClicked(_ campaignId: String, action: String, url: String?) {
        logger.debug("Click on campaign \(campaignId): \(action)")
        if let campaign = campaign(withId: campaignId) {
            fireCallback { $0.onMessageClick?(campaign, action) }
        }

        Task {
            // A click before the dwell means the person saw it: `displayed`
            // first, then `clicked`.
            await countAsDisplayed(campaignId)
            await trackImpression(campaignId: campaignId, kind: .click, elementId: action)

            // http(s) or an app deep link, through the app's link handler
            // first (`setLinkHandler`). `javascript:`/`data:`/`file:` URLs are
            // how authored content escapes its container: LinkRouter refuses
            // them before any handler sees them. Without a handler (or when it
            // declines) http(s) opens as before and an app deep link, which
            // an in-app message has no `onDeepLink` for, is not opened.
            guard let urlString = url?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let target = URL(string: urlString) else { return }

            await MainActor.run {
                _ = LinkRouter.route(target, source: .inApp, campaignId: campaignId) {
                    LinkRouter.openExternally(target)
                }
            }
        }
    }
}

// MARK: - Message View Protocol

public protocol InAppMessageViewDelegate: AnyObject {
    func messageViewDidAppear(_ campaignId: String)
    func messageViewDidDismiss(_ campaignId: String)
    /// A click inside the message. `action` is the element's own name (a
    /// button id, a link's `data-action`) - reported as `elementId`, never as
    /// the impression action. `url` is set for link activations, which the
    /// manager opens externally.
    func messageViewClicked(_ campaignId: String, action: String, url: String?)
}

// MARK: - Triggers

extension InAppMessagingManager {
    /// The /sync capability list plus `screen_context`, once.
    /// What the SDK's own renderer reports: native always; HTML, games and
    /// the embed allow-list with allowHtmlJsInAppMessages; author code only
    /// with allowCustomScriptsInAppMessages as well. The same words on every SDK.
    static func builtInCapabilities(allowHtml: Bool, allowCustomScripts: Bool) -> [String] {
        guard allowHtml else { return ["content.native", "placements", "content.data", "cards"] }
        let html = ["content.native", "placements", "content.data", "cards", "content.html", "content.game"] + ["content.embed"]
        return allowCustomScripts ? html + ["content.script"] : html
    }

    /// A host renderer's declared list as sent (Scan 8): `content.script` only
    /// with allowHtmlJsInAppMessages AND allowCustomScriptsInAppMessages on -
    /// the app's two switches. A declared list narrows, never turns custom
    /// code on by itself. The same rule as `placements.script`, on every SDK.
    static func narrowHostCapabilities(_ declared: [String], allowHtml: Bool, allowCustomScripts: Bool) -> [String] {
        allowHtml && allowCustomScripts ? declared : declared.filter { $0 != "content.script" }
    }

    static func withScreenContext(_ capabilities: [String]) -> [String] {
        capabilities.contains(ScreenClock.capability) ? capabilities : capabilities + [ScreenClock.capability]
    }

    /**
     The app reported a screen (`trackScreen` -> `Screen Viewed`). A new
     screen restarts the time_on_screen clock and re-arms every campaign
     waiting on it; the same screen again changes nothing.
     */
    func screenViewed(_ screenName: String) {
        guard screenClock.enter(screenName) else { return }
        scheduleScreenCheck()
    }

    private func cancelScreenCheck() {
        let pending: DispatchWorkItem? = withState {
            defer { screenCheck = nil }
            return screenCheck
        }
        pending?.cancel()
    }

    /// Seconds still to wait for the nearest time_on_screen trigger on this screen, nil = none waits.
    func nextScreenDeadline() -> TimeInterval? {
        guard enabled, screenClock.isVisible else { return nil }
        let elapsed = screenClock.seconds
        let current = screenClock.name
        var next: TimeInterval?
        for campaign in withState({ activeCampaigns }) where !screenClock.hasFired(campaign.id) {
            for t in campaign.triggers ?? [] {
                guard let need = ScreenClock.thresholdSeconds(t),
                      ScreenClock.screenNameMatches(t.screenName, current) else { continue }
                let wait = max(0, need - elapsed)
                next = min(next ?? wait, wait)
            }
        }
        return next
    }

    /// Arm one timer for the nearest time_on_screen deadline (none while backgrounded).
    func scheduleScreenCheck() {
        cancelScreenCheck()
        guard let wait = nextScreenDeadline() else { return }
        let work = DispatchWorkItem { [weak self] in self?.screenCheckDue() }
        withState { screenCheck = work }
        DispatchQueue.main.asyncAfter(deadline: .now() + wait + 0.05, execute: work)
    }

    /**
     The campaigns whose time_on_screen is reached now, on this screen, and not
     yet fired for this visit - marked fired, and shown through the ONE display
     path (slot, gap, caps), like every other trigger.
     */
    @discardableResult
    func screenCheckDue() -> [String] {
        guard enabled, screenClock.isVisible else { return [] }
        let elapsed = screenClock.seconds
        let current = screenClock.name
        let due = withState({ activeCampaigns }).filter { campaign in
            !screenClock.hasFired(campaign.id) && (campaign.triggers ?? []).contains { t in
                guard let need = ScreenClock.thresholdSeconds(t) else { return false }
                return ScreenClock.screenNameMatches(t.screenName, current) && elapsed + 0.001 >= need
            }
        }.map(\.id)
        due.forEach { screenClock.markFired($0) }
        if !due.isEmpty {
            let ids = Set(due)
            Task { [weak self] in await self?.displayFirstEligible(from: { ids.contains($0.id) }) }
        }
        scheduleScreenCheck()
        return due
    }

    /**
     The user just tapped a push - show anything waiting on that.

     Syncs FIRST, deliberately: a push tap is a moment where the freshest
     eligibility matters, and the tap has just brought the app to the
     foreground anyway.

     This used to call `sync()` - which, with no such method on this class,
     resolved to the C library's `sync(2)` (flush file-system buffers). It
     compiled, did nothing useful, and the campaign list was never refreshed.
     */
    func onPushTapped() async {
        await syncCampaigns(force: true)
        await displayFirstEligible(from: { campaign in
            (campaign.triggers ?? []).contains { $0.type == "push_notification_tap" }
        })
    }

    /**
     An event just happened in the app - show anything waiting on it, through
     the same gates as every other display (see displayFirstEligible).

     NO server eligibility re-check: the server sent this campaign because the
     user matched it. The device evaluates only what the server cannot know.
     */
    func onEventTracked(_ eventName: String, properties: [String: Any]) {
        guard !eventName.isEmpty, enabled else { return }
        let candidates = withState { activeCampaigns }
        let hasMatch = candidates.contains { campaign in
            (campaign.triggers ?? []).contains { t in
                t.type == "event" && t.event == eventName && Self.triggerFilterMatches(t, properties)
            }
        }
        guard hasMatch else { return }
        Task {
            // One per event: a single action should not stack modals.
            await displayFirstEligible(from: { campaign in
                (campaign.triggers ?? []).contains { t in
                    t.type == "event" && t.event == eventName && Self.triggerFilterMatches(t, properties)
                }
            })
        }
    }

    /// A trigger's own property condition. No condition matches on the event
    /// name alone; an UNKNOWN operator does not match - failing closed.
    static func triggerFilterMatches(_ trigger: InAppTrigger, _ properties: [String: Any]) -> Bool {
        // The editor's property conditions ("cart_value gte 150"): ALL must hold.
        for c in trigger.conditions ?? [] where !c.property.isEmpty {
            if !conditionHolds(c.operator, readProperty(properties, c.property), c.value?.value) { return false }
        }
        guard let attribute = trigger.attribute else { return true }
        return conditionHolds(trigger.operator, properties[attribute], trigger.value?.value)
    }

    /// A property by name, or by a dotted path for a nested one (`cart.total`).
    private static func readProperty(_ properties: [String: Any], _ path: String) -> Any? {
        if let v = properties[path] { return v }
        var cur: Any? = properties
        for part in path.split(separator: ".") {
            guard let dict = cur as? [String: Any] else { return nil }
            cur = dict[String(part)]
        }
        return cur
    }

    /// One condition - the web SDK's inAppConditionHolds and Android's: numbers
    /// compare as numbers; an UNKNOWN operator does not match (fail closed).
    static func conditionHolds(_ op: String?, _ actual: Any?, _ expected: Any?) -> Bool {
        let present = actual != nil && !(actual is NSNull)
        let a = Self.number(actual)
        let b = Self.number(expected)
        let bothNumbers = !a.isNaN && !b.isNaN
        func text(_ v: Any?) -> String { v.map { String(describing: $0) } ?? "" }
        let same = bothNumbers ? a == b : text(actual) == text(expected)
        switch op {
        case nil, "equals", "eq": return same
        case "not_equals", "neq": return !same
        case "greater_than", "gt": return present && bothNumbers && a > b
        case "gte": return present && bothNumbers && a >= b
        case "less_than", "lt": return present && bothNumbers && a < b
        case "lte": return present && bothNumbers && a <= b
        case "contains": return text(actual).contains(text(expected))
        case "not_contains": return !text(actual).contains(text(expected))
        case "exists": return present
        case "not_exists": return !present
        default: return false
        }
    }

    private static func number(_ v: Any?) -> Double {
        if let d = v as? Double { return d.isFinite ? d : .nan }
        if let i = v as? Int { return Double(i) }
        if let n = v as? NSNumber, !(v is Bool) { return n.doubleValue }
        if let s = v as? String, !s.trimmingCharacters(in: .whitespaces).isEmpty, let d = Double(s.trimmingCharacters(in: .whitespaces)) { return d }
        return .nan
    }

    /**
     Re-evaluate when an attribute changes.

     FAST PATH: a campaign already on this device whose attribute_threshold is
     now satisfied displays with no round trip. SLOW PATH: a WATCHED attribute
     can make the user newly eligible for a campaign the device has never been
     sent - only the server can know, so that forces a sync. Unwatched
     attributes cost nothing.
     */
    func attributesDidChange(_ keys: [String]) {
        guard enabled else { return }
        checkAttributeThresholds(keys)

        let watched = withState { watchedAttributes }
        guard !watched.isEmpty, keys.contains(where: { watched.contains($0) }) else { return }

        Task { await syncCampaigns(force: true) }
    }

    /// Display a held campaign whose `attribute_threshold` is now met -
    /// against the CURRENT value, through the common display gates.
    private func checkAttributeThresholds(_ changedKeys: [String]) {
        guard !changedKeys.isEmpty else { return }
        let attributes = identityManager.getUserAttributes()
        let matches: (InAppCampaign) -> Bool = { campaign in
            (campaign.triggers ?? []).contains { t in
                t.type == "attribute_threshold"
                    && t.attribute.map { changedKeys.contains($0) } == true
                    && Self.triggerFilterMatches(t, attributes)
            }
        }
        let candidates = withState { activeCampaigns }
        guard candidates.contains(where: matches) else { return }
        Task { await displayFirstEligible(from: matches) }
    }
}
