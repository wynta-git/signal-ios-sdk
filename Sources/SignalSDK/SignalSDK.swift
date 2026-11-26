import Foundation
import UIKit
import UserNotifications

/// Signal iOS SDK — main entry point.
///
/// Typical usage:
/// ```swift
/// // AppDelegate.application(_:didFinishLaunchingWithOptions:)
/// SignalSDK.shared.initSDK(config: SignalConfig(clientId: "…", clientSecret: "…"))
/// SignalSDK.shared.handleAppLaunch(options: launchOptions)   // cold-start push detection
///
/// // After determining auth state (anonymous or logged-in)
/// SignalSDK.shared.setIdentity(IdentityPayload(userId: userId))
///
/// // After login
/// SignalSDK.shared.setIdentity(IdentityPayload(userId: realUserId))
///
/// // After logout — generate a new anonymous UUID, then re-identify
/// SignalSDK.shared.clearIdentity()
/// SignalSDK.shared.setIdentity(IdentityPayload(userId: UUID().uuidString))
/// ```
///
/// Push notification wiring (AppDelegate):
/// ```swift
/// func application(_ application: UIApplication,
///                  didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
///     SignalSDK.shared.registerDeviceToken(deviceToken)   // raw APNs token (fallback only)
/// }
///
/// // If the app also integrates Firebase Messaging, register the real FCM token instead —
/// // this is what the backend needs to actually deliver pushes via FCM:
/// // MessagingDelegate:
/// func messaging(_ messaging: Messaging, didReceiveRegistrationToken fcmToken: String?) {
///     guard let fcmToken else { return }
///     SignalSDK.shared.registerFcmToken(fcmToken)
/// }
///
/// // UNUserNotificationCenterDelegate:
/// func userNotificationCenter(_ center: UNUserNotificationCenter,
///                             willPresent notification: UNNotification,
///                             withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
///     SignalSDK.shared.handleForegroundNotification(notification, completionHandler: completionHandler)
/// }
///
/// func userNotificationCenter(_ center: UNUserNotificationCenter,
///                             didReceive response: UNNotificationResponse,
///                             withCompletionHandler completionHandler: @escaping () -> Void) {
///     SignalSDK.shared.handleNotificationResponse(response)
///     completionHandler()
/// }
/// ```
public final class SignalSDK {

    public static let shared = SignalSDK()

    private var state = SDKState()
    private let lock  = NSLock()

    private var eventService:    EventService?
    private var identityService: IdentityService?
    private let telegramService = TelegramService()
    private var lifecycleService: LifecycleService?
    private var notificationInboxService: NotificationInboxService?

    // Stores notification userInfo from cold-start launch until identity is available
    private var pendingColdStartNotification: [AnyHashable: Any]?

    // Strong reference to the currently-shown in-app popup — nothing else retains it.
    private var currentPopup: InAppPopupWindow?
    // Set in displayNotification() for whichever notification is currently shown — read by
    // onInAppInteraction() on "clicked" to decide whether a blocking (force-update) popup's
    // isInAppPopupVisible/currentPopup guards should stay set even after the CTA tap is reported.
    private var currentNotificationBlocking = false

    // Registered by the host app to receive in-app message CTA taps whose action is
    // "deep_link" — see InAppActionHandler's doc comment for why this is a direct callback
    // rather than a userInfo-based hand-off like push's notification_tap_action_1.
    private var inAppActionListener: InAppActionHandler?

    // A custom event that missed its first on_custom_event check (sendEvent, below) gets
    // rechecked every time notificationCache next refreshes (replayPendingCustomEvents, called
    // from checkInbox), until it matches or this TTL elapses — mirrors the identical race/fix
    // in reactnativesignalsdk's thunks.ts and the Android SDK's SignalSDK.kt. A miss at the
    // moment sendEvent() runs doesn't mean no campaign targets it — a host app's own event
    // (e.g. a "lobby_loaded"-style first-screen-loaded event) commonly resolves its own data
    // fetch and calls sendEvent faster than this SDK's setIdentity -> checkInbox -> fetchInbox
    // round trip populates notificationCache. Worse, setIdentity's own flow genuinely refreshes
    // the cache TWICE in quick succession for a fresh login (the anonymous pre-login identity's
    // always-empty inbox, then the real identity's real one) — a "retry exactly once" design
    // would consume (and lose) the buffered event against the first, empty refresh, before the
    // real data it actually needed ever arrived. Only a TTL expiry or a successful match ever
    // removes an entry.
    private struct PendingCustomEvent {
        let eventName: String
        let firedAt: Date
    }
    private let pendingCustomEventTTL: TimeInterval = 15
    // Guarded by `lock` (the same lock `state` uses) — sendEvent() can be called from any
    // thread the host app chooses, not just whatever queue fetchInbox's completion lands on.
    private var pendingCustomEvents: [PendingCustomEvent] = []

    private static let isoFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale     = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        f.timeZone   = TimeZone(identifier: "UTC")
        return f
    }()

    private static let qaPrefix    = "QA_"
    private static let prodBaseUrl = "https://api.wynta.com/api/v1"
    private static let qaBaseUrl   = "https://qa-app.fozilpartners.com/api/v1"

    /// Notification category identifier for SDK-rendered campaign pushes. The host app's
    /// Notification Content Extension target's Info.plist must set
    /// `NSExtensionAttributes > UNNotificationExtensionCategory` to this same string so iOS
    /// routes `branded`/`hero_banner` pushes to `PushNotificationContentViewController` when
    /// expanded. Registered automatically by `requestNotificationPermission(completion:)`.
    public static let pushCategoryIdentifier = "wynta_rich_push"

    private init() {}

    // ── Init ──────────────────────────────────────────────────────────────────

    /// Initialize the SDK. Call once from `AppDelegate.application(_:didFinishLaunchingWithOptions:)`.
    /// Does not require an identity — call `setIdentity(_:completion:)` immediately after.
    ///
    /// Prefix `clientId` with `QA_` to route all traffic to the QA environment.
    /// The prefix is stripped before being sent in API headers.
    public func initSDK(config: SignalConfig) {
        precondition(!config.clientId.isEmpty,     "clientId must not be empty")
        precondition(!config.clientSecret.isEmpty, "clientSecret must not be empty")

        if config.debug { Logger.enable() }

        // Wire up API logging callback
        ApiLogger.callback = config.onApiLog

        // Strip QA_ prefix and resolve the correct base URL
        let isQa       = config.clientId.hasPrefix(Self.qaPrefix)
        let cleanId    = isQa ? String(config.clientId.dropFirst(Self.qaPrefix.count)) : config.clientId
        let baseUrl    = isQa ? Self.qaBaseUrl : Self.prodBaseUrl

        Logger.log("initSDK | env=\(isQa ? "QA" : "PROD") | baseUrl=\(baseUrl)")

        let deviceService = DeviceService()
        let esvc  = EventService(deviceService: deviceService)
        let isvc  = IdentityService()
        let nsvc  = NotificationInboxService()
        let lsvc  = LifecycleService(
            getState:   { [weak self] in self?.getState() ?? SDKState() },
            emit:       { [weak self] eventName in self?.emitLifecycleEvent(eventName) },
            checkInbox: { [weak self] in self?.checkInbox() }
        )

        eventService     = esvc
        identityService  = isvc
        notificationInboxService = nsvc
        lifecycleService = lsvc

        // Restore persisted APNs token so it's available before setIdentity is called
        let savedToken = Storage.shared.get(StorageKey.apnsToken)

        updateState { s in
            var s = s
            s.clientId       = cleanId
            s.clientSecret   = config.clientSecret
            s.baseUrl        = baseUrl
            s.userId         = nil
            s.fcmToken       = savedToken
            s.appOpenTracked = false
            s.initialized    = true
            return s
        }

        if savedToken != nil { Logger.log("APNs token restored from storage") }

        // Fresh session on every cold launch
        SessionService.shared.reset()
        _ = SessionService.shared.getSessionId()

        lsvc.start()

        Logger.log("SDK initialized | session=\(SessionService.shared.getSessionId()) | call setIdentity() next")
    }

    // ── Push Notifications ────────────────────────────────────────────────────

    /// Call from `AppDelegate.application(_:didFinishLaunchingWithOptions:)` to detect cold-start
    /// notification taps. The SDK stores the payload and fires `notification_opened` automatically
    /// after the first successful `setIdentity` call.
    public func handleAppLaunch(options: [UIApplication.LaunchOptionsKey: Any]?) {
        guard let userInfo = options?[.remoteNotification] as? [AnyHashable: Any] else { return }
        Logger.log("Cold-start notification detected — will track after setIdentity")
        pendingColdStartNotification = userInfo
    }

    /// Registers the category (`pushCategoryIdentifier`) that routes campaign pushes to a host
    /// app's `WyntaNotificationContent`-style Content Extension on expand. Safe to call even if
    /// the host app (or another SDK, e.g. MoEngage) also registers its own categories elsewhere —
    /// this merges into whatever's already registered rather than replacing it, since
    /// `UNUserNotificationCenter.setNotificationCategories` overwrites the *entire* set and two
    /// independent callers each calling it with only their own category would clobber each other.
    ///
    /// Call this directly if the host app already owns its own authorization request flow (e.g.
    /// alongside another push SDK) — `requestNotificationPermission` below calls this internally
    /// too, so apps that only integrate SignalSDK's push handling don't need to call both.
    public func registerPushCategory() {
        let category = UNNotificationCategory(
            identifier: Self.pushCategoryIdentifier,
            actions: [],
            intentIdentifiers: [],
            options: []
        )
        UNUserNotificationCenter.current().getNotificationCategories { existing in
            UNUserNotificationCenter.current().setNotificationCategories(existing.union([category]))
        }
    }

    /// Request notification authorization (alert, sound, badge).
    /// Call once during onboarding or first launch.
    public func requestNotificationPermission(completion: @escaping (Bool, Error?) -> Void) {
        registerPushCategory()

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            Logger.log("Notification permission: \(granted ? "granted" : "denied")")
            DispatchQueue.main.async { completion(granted, error) }
        }
    }

    /// Call from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    /// Converts the raw token to a hex string, persists it to UserDefaults, and updates the
    /// backend via `setIdentity` if a user is already identified.
    ///
    /// - Note: This is the raw APNs device token, not an FCM registration token. Push delivery
    ///   goes through FCM, which requires the actual FCM token — if the app also integrates
    ///   Firebase Messaging, call `registerFcmToken(_:)` from
    ///   `MessagingDelegate.messaging(_:didReceiveRegistrationToken:)` instead/as well, since
    ///   that's the value the backend actually needs to deliver pushes.
    public func registerDeviceToken(_ deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        Logger.log("APNs token registered: \(token)")
        Storage.shared.set(StorageKey.apnsToken, token)
        updateState { s in var s = s; s.fcmToken = token; return s }
        let current = getState()
        if current.initialized, let userId = current.userId, !userId.isEmpty {
            setIdentity(IdentityPayload(userId: userId, fcmToken: token))
        }
    }

    /// Call from `MessagingDelegate.messaging(_:didReceiveRegistrationToken:)` (Firebase
    /// Messaging) with the actual FCM registration token. This is what the backend needs to
    /// deliver pushes via FCM — the raw APNs token from `registerDeviceToken(_:)` is not a
    /// valid substitute. Persists it and updates the backend via `setIdentity` if a user is
    /// already identified.
    public func registerFcmToken(_ fcmToken: String) {
        Logger.log("FCM token registered: \(fcmToken)")
        Storage.shared.set(StorageKey.apnsToken, fcmToken)
        updateState { s in var s = s; s.fcmToken = fcmToken; return s }
        let current = getState()
        if current.initialized, let userId = current.userId, !userId.isEmpty {
            setIdentity(IdentityPayload(userId: userId, fcmToken: fcmToken))
        }
    }

    /// Call from `userNotificationCenter(_:willPresent:withCompletionHandler:)`.
    /// Ensures notifications are shown as banners with sound even when the app is in the foreground.
    public func handleForegroundNotification(
        _ notification: UNNotification,
        completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        if #available(iOS 14.0, *) {
            completionHandler([.banner, .sound, .badge])
        } else {
            completionHandler([.alert, .sound, .badge])
        }
    }

    /// Call from `userNotificationCenter(_:didReceive:withCompletionHandler:)`.
    /// Extracts campaign data and fires `notification_opened` (banner tap) or
    /// `notification_clicked` (action button tap).
    public func handleNotificationResponse(_ response: UNNotificationResponse) {
        let userInfo  = response.notification.request.content.userInfo
        let isDefault = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        let isDismiss = response.actionIdentifier == UNNotificationDismissActionIdentifier
        guard !isDismiss else { return }
        let actionId  = isDefault ? nil : response.actionIdentifier
        trackNotificationInteraction(userInfo: userInfo, actionId: actionId)
    }

    // ── Identity ──────────────────────────────────────────────────────────────

    /// Set or update the active identity. Pass the logged-in user ID or an anonymous UUID.
    ///
    /// On the **first call after `initSDK`** the SDK automatically fires:
    ///   `sdk_init` → `session_started` → `app_opened`
    ///
    /// Subsequent calls (e.g. login, APNs token refresh) only call the identify API.
    ///
    /// - Parameter completion: Optional result callback, invoked on the main thread.
    /// ISO 3166-1 alpha-2 region from the phone's region setting, e.g. "IN". Nil when there is
    /// none or it isn't two letters (e.g. the numeric "419" for Latin America).
    private static func deviceRegionCountry() -> String? {
        let code: String?
        if #available(iOS 16, *) {
            code = Locale.current.region?.identifier
        } else {
            code = Locale.current.regionCode
        }
        guard let c = code?.uppercased(), c.count == 2,
              c.unicodeScalars.allSatisfy({ ("A"..."Z").contains($0) }) else { return nil }
        return c
    }

    public func setIdentity(_ payload: IdentityPayload, completion: ((SDKResponse) -> Void)? = nil) {
        let current = getState()
        guard current.initialized else {
            completion?(SDKResponse(success: false, error: "SDK not initialized. Call initSDK() first."))
            return
        }

        let userId = payload.userId ?? current.userId
        guard let userId, !userId.isEmpty else {
            completion?(SDKResponse(success: false, error: "userId is required."))
            return
        }

        let fcmToken = payload.fcmToken ?? current.fcmToken

        // Flatten traits into a plain map so the backend receives snake_case keys
        var traitsMap: [String: Any] = [:]
        if let t = payload.traits {
            if let v = t.email            { traitsMap["email"]             = v }
            if let v = t.phone            { traitsMap["phone"]             = v }
            if let v = t.firstName        { traitsMap["first_name"]        = v }
            if let v = t.lastName         { traitsMap["last_name"]         = v }
            if let v = t.dateOfBirth      { traitsMap["date_of_birth"]     = v }
            if let v = t.country          { traitsMap["country"]           = v }
            if let v = t.currency         { traitsMap["currency"]          = v }
            if let v = t.language         { traitsMap["language"]          = v }
            if let v = t.kycStatus        { traitsMap["kyc_status"]        = v }
            if let v = t.vipLevel         { traitsMap["vip_level"]         = v }
            if let v = t.accountStatus    { traitsMap["account_status"]    = v }
            if let v = t.registrationDate { traitsMap["registration_date"] = v }
            if let v = t.brandId          { traitsMap["brand_id"]          = v }
            traitsMap.merge(t.custom) { _, new in new }
        }
        // Always merge fcm_token into traits so it reaches the backend
        if let token = fcmToken { traitsMap["fcm_token"] = token }

        // Always report the running platform and that this identity came from the client SDK
        traitsMap["app_platform"] = "ios"
        traitsMap["apk_installed_from_client"] = true

        // CRM targeting traits, filled from the device unless the app passed its own value or
        // is unsetting the key (the backend rejects a key in both traits and unset_traits).
        //  - timezone: IANA name (e.g. Asia/Kolkata), never an offset — local-time delivery.
        //  - device_platform: APK / IOS — push & test campaign target platforms.
        let unset = Set(payload.unsetTraits ?? [])
        if traitsMap["timezone"] == nil && !unset.contains("timezone") {
            traitsMap["timezone"] = TimeZone.current.identifier
        }
        if traitsMap["device_platform"] == nil && !unset.contains("device_platform") {
            traitsMap["device_platform"] = "IOS"
        }
        //  - country: ISO alpha-2 from the phone's region setting (Settings → General → Language
        //    & Region), for country-based scheduling. That's the region picked in Settings, not
        //    where the user actually is. Left out when there's no region. An app-passed value wins.
        if traitsMap["country"] != nil {
            if traitsMap["country_source"] == nil { traitsMap["country_source"] = "app" }
        } else if !unset.contains("country") && !unset.contains("country_source"),
                  let country = Self.deviceRegionCountry() {
            traitsMap["country"] = country
            traitsMap["country_source"] = "device_locale"
        }

        // Persist APNs token so it survives app restarts
        if let token = fcmToken { Storage.shared.set(StorageKey.apnsToken, token) }

        // Update in-memory state before the network call
        updateState { s in var s = s; s.userId = userId; s.fcmToken = fcmToken; return s }

        let request = IdentifyRequest(
            user_id:      userId,
            anonymous_id: payload.anonymousId,
            traits:       traitsMap.isEmpty ? nil : traitsMap,
            unset_traits: payload.unsetTraits,
            timestamp:    payload.timestamp ?? Self.isoFormatter.string(from: Date())
        )

        Logger.log("setIdentity → user: \(userId)")

        let wasTracked   = current.appOpenTracked
        let clientId     = current.clientId!
        let clientSecret = current.clientSecret!
        let baseUrl      = current.baseUrl

        identityService?.identifyPlayer(request, clientId: clientId, clientSecret: clientSecret, baseUrl: baseUrl) { [weak self] result in
            guard let self else { return }
            if result.success && !wasTracked {
                self.updateState { s in var s = s; s.appOpenTracked = true; return s }
                // Auto-track init bundle — same order as Android + RN SDKs
                ["sdk_init", "session_started", "app_opened"].forEach { self.emitLifecycleEvent($0) }
                // Flush cold-start notification interaction now that identity is established
                if let pending = self.pendingColdStartNotification {
                    self.pendingColdStartNotification = nil
                    self.trackNotificationInteraction(userInfo: pending)
                }
            }

            // Inbox is per-user — refetch whenever the identified user actually changes. This
            // covers both the cold-start case (current.userId was nil) and a later login that
            // switches from an anonymous id to a real user id. app_foreground never fires on a
            // fresh launch, so the cold-start case isn't otherwise covered.
            if result.success && userId != current.userId {
                self.checkInbox()
            }

            DispatchQueue.main.async { completion?(result) }
        }
    }

    /// Clear the active identity (call on logout).
    /// Generate a new anonymous UUID and call `setIdentity(_:)` immediately after.
    public func clearIdentity() {
        updateState { s in var s = s; s.userId = nil; return s }
        Logger.log("Identity cleared")
    }

    // ── Telegram ──────────────────────────────────────────────────────────────

    /// Link the logged-in player's account to the brand's Telegram bot.
    ///
    /// Requests a one-time link for the current identity (the user ID set with `setIdentity(_:)`)
    /// and opens it straight away — in the Telegram app, or the browser if Telegram isn't
    /// installed. The player presses Start in Telegram; the backend links the account and the bot
    /// replies "You're connected!". Nothing else is needed from the app.
    ///
    /// Call it after login (not with the anonymous identity), e.g. from a "Connect Telegram" button.
    ///
    /// - Parameter completion: Optional result callback, invoked on the main thread. See
    ///   `TelegramLinkResult` for the error codes.
    public func linkTelegram(completion: ((TelegramLinkResult) -> Void)? = nil) {
        let current = getState()
        let finish: (TelegramLinkResult) -> Void = { result in
            DispatchQueue.main.async { completion?(result) }
        }
        guard current.initialized, let clientId = current.clientId, let clientSecret = current.clientSecret else {
            finish(TelegramLinkResult(success: false, errorCode: "not_initialized", error: "SDK not initialized. Call initSDK() first.")); return
        }
        guard let userId = current.userId, !userId.isEmpty else {
            finish(TelegramLinkResult(success: false, errorCode: "no_identity", error: "No identity set. Call setIdentity() with the logged-in user first.")); return
        }
        // The backend ignores identify for "anon…" ids, so they can never be linked.
        guard !userId.hasPrefix("anon") else {
            finish(TelegramLinkResult(success: false, errorCode: "anonymous_identity", error: "Current identity is anonymous. Call linkTelegram() after login.")); return
        }

        telegramService.requestLinkToken(userId: userId, clientId: clientId, clientSecret: clientSecret, baseUrl: current.baseUrl) { result in
            guard result.success, let link = result.url, let url = URL(string: link) else {
                finish(result); return
            }
            // Hand the t.me link to iOS: the Telegram app if installed, otherwise Safari.
            DispatchQueue.main.async {
                UIApplication.shared.open(url, options: [:]) { opened in
                    if opened {
                        Logger.log("linkTelegram: opened link for @\(result.botUsername ?? "")")
                        completion?(result)
                    } else {
                        Logger.error("linkTelegram: iOS couldn't open \(link)")
                        completion?(TelegramLinkResult(success: false, url: link, botUsername: result.botUsername,
                                                       errorCode: "open_failed", error: "iOS couldn't open the Telegram link"))
                    }
                }
            }
        }
    }

    // ── Events ────────────────────────────────────────────────────────────────

    /// Track a custom event.
    ///
    /// - Parameters:
    ///   - eventName:  Non-empty event name (e.g. `"deposit_success"`).
    ///   - properties: Arbitrary key-value properties. Supports nested dictionaries and arrays.
    ///                 Reserved keys (`user_id`, `session_id`, `event_id`, etc.) are silently removed.
    ///   - completion: Optional result callback, invoked on the main thread.
    public func sendEvent(
        _ eventName: String,
        properties: [String: Any] = [:],
        completion: ((SDKResponse) -> Void)? = nil
    ) {
        let current = getState()
        guard current.initialized else {
            completion?(SDKResponse(success: false, error: "SDK not initialized. Call initSDK() first."))
            return
        }
        guard let userId = current.userId, !userId.isEmpty else {
            completion?(SDKResponse(success: false, error: "No identity set. Call setIdentity() first."))
            return
        }
        precondition(!eventName.isEmpty, "eventName must not be empty")

        // on_custom_event evaluation — purely local, no network dependency, so it runs
        // regardless of whether the /events/track call below succeeds. A miss here is buffered
        // (see PendingCustomEvent's doc comment above) rather than dropped, since it may just
        // mean notificationCache hasn't been populated yet.
        if !tryMatchCustomEvent(eventName) {
            bufferPendingCustomEvent(eventName)
        }

        guard let event = eventService?.buildEvent(eventName: eventName, properties: properties, userId: userId) else { return }
        Logger.log("sendEvent: \(eventName) | event_id=\(event.event_id)")

        let clientId     = current.clientId!
        let clientSecret = current.clientSecret!
        let baseUrl      = current.baseUrl

        eventService?.trackEvent(event, clientId: clientId, clientSecret: clientSecret, baseUrl: baseUrl) { result in
            DispatchQueue.main.async { completion?(result) }
        }
    }

    // ── Screens & In-App Notifications ───────────────────────────────────────

    /// Call once (e.g. from `application(_:didFinishLaunchingWithOptions:)`) to receive in-app
    /// "deep_link" CTA taps.
    public func setInAppActionListener(_ listener: InAppActionHandler?) {
        inAppActionListener = listener
    }

    /// Call this whenever a screen becomes visible to the user. The SDK stores the current
    /// screen, fires the `screen_viewed` analytics event, and evaluates any cached in-app
    /// notifications targeting this screen — all without making a network request from this
    /// call itself (the inbox is cached from the last `checkInbox()` fetch).
    public func trackScreen(_ screenName: String) {
        guard !screenName.isEmpty else {
            Logger.log("trackScreen: screenName must not be empty")
            return
        }
        let current = getState()
        guard current.initialized else {
            Logger.log("trackScreen skipped — SDK not initialized")
            return
        }

        let referrer = current.currentScreen
        updateState { s in
            var s = s
            s.previousScreen = current.currentScreen
            s.currentScreen  = screenName
            return s
        }

        if let userId = current.userId, !userId.isEmpty, current.clientId != nil, current.clientSecret != nil {
            var props: [String: Any] = ["screen_name": screenName]
            if let referrer { props["referrer"] = referrer }
            trackDirectEvent("screen_viewed", properties: props, userId: userId)
        }

        guard !current.isInAppPopupVisible else { return } // don't stack a popup on rapid navigation

        if let notification = TriggerEngine.findEligibleNotification(
            notifications: current.notificationCache,
            event: .screenLoad(screenName: screenName),
            handledIds: current.handledInAppNotificationIds
        ) {
            displayNotification(notification)
        }
    }

    // ── Internal ──────────────────────────────────────────────────────────────

    private func trackNotificationInteraction(userInfo: [AnyHashable: Any], actionId: String? = nil) {
        let campaignId = userInfo["campaign_id"] as? String
                      ?? userInfo["wynta_campaign_id"] as? String
        guard let campaignId else { return }

        let eventName = (actionId != nil) ? "notification_clicked" : "notification_opened"

        var props: [String: Any] = [
            "campaign_id":       campaignId,
            "notification_type": userInfo["notification_type"] as? String ?? "promotional",
            "channel":           userInfo["channel"] as? String ?? "push",
        ]
        if let v = userInfo["campaign_name"] as? String { props["campaign_name"] = v }
        if let v = userInfo["template_id"]   as? String { props["template_id"]   = v }
        if let v = userInfo["deep_link"]     as? String { props["deep_link"]     = v }
        if let aid = actionId                           { props["action_id"]     = aid }
        // Lowercased to match the native Android SDK, which normalizes this at parse time
        // (PushNotificationPayload.kt) before it ever reaches an analytics property.
        if let v = userInfo["notification_tap_type"]    as? String { props["notification_tap_type"]     = v.lowercased() }
        if let v = userInfo["notification_tap_action_1"] as? String { props["notification_tap_action_1"] = v }
        if let v = userInfo["notification_tap_action_2"] as? String { props["notification_tap_action_2"] = v }

        Logger.log("Push interaction: \(eventName) | campaign=\(campaignId)")
        sendEvent(eventName, properties: props)
    }

    private func emitLifecycleEvent(_ eventName: String) {
        let current = getState()
        guard current.initialized, let userId = current.userId, !userId.isEmpty else { return }
        trackDirectEvent(eventName, properties: [:], userId: userId)
    }

    // Sends an event straight through EventService, bypassing sendEvent()'s on_custom_event
    // trigger check — used for interaction/lifecycle events that must not themselves be able
    // to re-trigger an in-app popup.
    private func trackDirectEvent(_ eventName: String, properties: [String: Any], userId: String) {
        let current = getState()
        guard let event = eventService?.buildEvent(eventName: eventName, properties: properties, userId: userId) else { return }
        Logger.log("trackDirectEvent: \(eventName) | event_id=\(event.event_id)")
        let clientId     = current.clientId!
        let clientSecret = current.clientSecret!
        let baseUrl      = current.baseUrl
        eventService?.trackEvent(event, clientId: clientId, clientSecret: clientSecret, baseUrl: baseUrl) { _ in }
    }

    /// Fetches the notification inbox, caches it for `trackScreen`/`sendEvent` trigger checks,
    /// and — unless a popup is already showing — evaluates the on_session_start trigger and
    /// displays the first eligible match. Called after the first identity is set, whenever the
    /// identified user changes, and on every app_foreground.
    private func checkInbox() {
        let current = getState()
        guard current.initialized,
              let userId = current.userId, !userId.isEmpty,
              let clientId = current.clientId,
              let clientSecret = current.clientSecret else {
            Logger.log("checkInbox skipped — no active identity")
            return
        }

        notificationInboxService?.fetchInbox(
            userId: userId, clientId: clientId, clientSecret: clientSecret, baseUrl: current.baseUrl
        ) { [weak self] inbox, error in
            guard let self else { return }
            guard let inbox else {
                Logger.error("checkInbox failed: \(error ?? "unknown error")")
                return
            }
            Logger.log("checkInbox → \(inbox.notifications.count) notification(s)")
            self.updateState { s in var s = s; s.notificationCache = inbox.notifications; return s }

            // Give any custom event that fired (and missed) before this cache was ready one
            // retroactive chance now that it's current. See PendingCustomEvent's doc comment
            // above for the full race this closes.
            self.replayPendingCustomEvents()

            let latest = self.getState()
            guard !latest.isInAppPopupVisible else { return } // don't stack a popup on top of one already shown

            if let notification = TriggerEngine.findEligibleNotification(
                notifications: inbox.notifications,
                event: .sessionStart,
                handledIds: latest.handledInAppNotificationIds
            ) {
                self.displayNotification(notification)
            }
        }
    }

    // Checks notificationCache for an on_custom_event campaign matching eventName and, if
    // found, requests the native in-app popup. Returns whether it matched — used by sendEvent()
    // to decide whether to buffer a miss, and by replayPendingCustomEvents() to recheck a
    // buffered miss without re-buffering a second miss itself.
    private func tryMatchCustomEvent(_ eventName: String) -> Bool {
        let current = getState()
        guard !current.isInAppPopupVisible else { return false } // don't stack a popup on top of one already shown
        guard let notification = TriggerEngine.findEligibleNotification(
            notifications: current.notificationCache,
            event: .customEvent(eventName: eventName),
            handledIds: current.handledInAppNotificationIds
        ) else { return false }
        displayNotification(notification)
        return true
    }

    private func bufferPendingCustomEvent(_ eventName: String) {
        lock.lock()
        pendingCustomEvents.removeAll { $0.eventName == eventName }
        pendingCustomEvents.append(PendingCustomEvent(eventName: eventName, firedAt: Date()))
        lock.unlock()
    }

    // Called right after notificationCache is refreshed (checkInbox) — rechecks every buffered
    // event against the now-current cache, oldest-first. A hit consumes the entry and displays
    // the popup, same as a normal first-time match. A miss keeps the entry buffered (within
    // TTL) rather than discarding it — see PendingCustomEvent's own doc comment for why a
    // single retry isn't enough for this SDK's own login flow.
    private func replayPendingCustomEvents() {
        lock.lock()
        let toProcess = pendingCustomEvents
        pendingCustomEvents = []
        lock.unlock()

        guard !toProcess.isEmpty else { return }

        let now = Date()
        var stillPending: [PendingCustomEvent] = []
        for pending in toProcess {
            guard now.timeIntervalSince(pending.firedAt) <= pendingCustomEventTTL else { continue } // expired — drop it
            let matched = tryMatchCustomEvent(pending.eventName)
            Logger.log("replaying buffered custom event '\(pending.eventName)' — match=\(matched)")
            if !matched { stillPending.append(pending) }
        }
        guard !stillPending.isEmpty else { return }
        lock.lock()
        // Merge back rather than overwrite — a new miss could have been buffered by a
        // concurrent sendEvent() call while this loop was running.
        pendingCustomEvents.append(contentsOf: stillPending)
        lock.unlock()
    }

    // Shared by the session-start path (checkInbox) and the screen-load/custom-event paths
    // (trackScreen, sendEvent) — marks the notification handled, guards further popups until
    // this one is dismissed, and hands off to the native renderer.
    private func displayNotification(_ notification: InboxNotification) {
        updateState { s in
            var s = s
            s.handledInAppNotificationIds.append(notification.notification_id)
            s.isInAppPopupVisible = true
            return s
        }

        guard currentPopup == nil else {
            Logger.log("displayNotification: a popup is already showing — skipped \(notification.notification_id)")
            return
        }

        Logger.log("displayNotification: showing \(notification.notification_id)")

        currentNotificationBlocking = notification.blocking
        let popup = InAppPopupWindow()
        currentPopup = popup
        popup.present(notification: notification) { [weak self] interactionType, ctaLabel, ctaAction, ctaValue in
            self?.onInAppInteraction(
                type: interactionType,
                notificationId: notification.notification_id,
                campaignId: notification.campaign_id,
                ctaLabel: ctaLabel,
                ctaAction: ctaAction,
                ctaValue: ctaValue
            )
        }
    }

    // Reported back by InAppPopupWindow for shown/clicked/dismissed. `shown` also marks the
    // notification read; `clicked`/`dismissed` clear the popup-visible guard. ctaAction/ctaValue
    // are only non-nil for "clicked" — used to hand "deep_link" taps to inAppActionListener.
    private func onInAppInteraction(
        type: String,
        notificationId: String,
        campaignId: String,
        ctaLabel: String?,
        ctaAction: String? = nil,
        ctaValue: String? = nil
    ) {
        let current = getState()
        guard let userId = current.userId, !userId.isEmpty,
              let clientId = current.clientId,
              let clientSecret = current.clientSecret else { return }

        Logger.log("onInAppInteraction: \(type) | notification=\(notificationId)")

        switch type {
        case "shown":
            trackDirectEvent(
                "in_app_notification_viewed",
                properties: ["notification_id": notificationId, "campaign_id": campaignId],
                userId: userId
            )
            // A blocking (force-update) popup is never marked read just for having been shown —
            // the user hasn't done anything yet, and since it can't be dismissed, marking it
            // read here would make it vanish from the inbox (unread_only=true) on the very next
            // fetch despite the user never having actually updated. It only stops being eligible
            // once the backend's own campaign targeting excludes the now-updated version.
            guard !currentNotificationBlocking else { return }
            notificationInboxService?.markNotificationsRead(
                [notificationId], userId: userId, clientId: clientId, clientSecret: clientSecret, baseUrl: current.baseUrl
            ) { error in
                if let error {
                    Logger.error("markNotificationsRead failed: \(error)")
                }
            }
        case "clicked":
            var props: [String: Any] = ["notification_id": notificationId, "campaign_id": campaignId]
            if let ctaLabel { props["cta_label"] = ctaLabel }
            trackDirectEvent("in_app_notification_clicked", properties: props, userId: userId)
            if ctaAction == "deep_link" {
                inAppActionListener?(ctaAction!, ctaValue, ctaLabel, notificationId, campaignId)
            }
            // A blocking (force-update) popup's "clicked" report doesn't mean the window went
            // away — InAppPopupWindow skips its own dismiss in that case — so isInAppPopupVisible
            // and currentPopup must stay set too, or displayNotification's "already showing"
            // guard would stop protecting against a second popup stacking on top of this one.
            if !currentNotificationBlocking {
                updateState { s in var s = s; s.isInAppPopupVisible = false; return s }
                currentPopup = nil
            }
        case "dismissed":
            trackDirectEvent(
                "in_app_notification_dismissed",
                properties: ["notification_id": notificationId, "campaign_id": campaignId],
                userId: userId
            )
            updateState { s in var s = s; s.isInAppPopupVisible = false; return s }
            currentPopup = nil
        default:
            break
        }
    }

    private func getState() -> SDKState {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    private func updateState(_ update: (SDKState) -> SDKState) {
        lock.lock(); defer { lock.unlock() }
        state = update(state)
    }
}
