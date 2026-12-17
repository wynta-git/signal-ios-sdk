import Foundation

// Parsed from the APNs `userInfo` dictionary for campaign pushes that use one of the SDK-
// rendered templates. `template` selects which fields the NSE / Content Extension read —
// see docs/push-templates.md for the full contract.
internal struct PushNotificationPayload {
    // "avatar" template — the value the backend sends in `template`. The avatar image comes
    // in banner_url (imageUrl here), else image_url (richImageUrl).
    static let templateAvatar = "avatar"
    // "countdown" / "countdown_bar" — a live countdown to timer_end_at. "countdown_bar" is drawn
    // as "countdown" for now (no progress bar yet), same as Android.
    static let templateCountdown = "countdown"
    static let templateCountdownBar = "countdown_bar"
    // "photo_carousel" — 2–5 images from `slides`, advancing by themselves.
    static let templatePhotoCarousel = "photo_carousel"
    static let maxSlides = 5

    var isCountdown: Bool { template == Self.templateCountdown || template == Self.templateCountdownBar }

    let template: String
    let title: String
    let body: String
    let accentColorHex: String?
    let imageUrl: String?
    // The composer's "Add a rich image" — full-width image above the title/body on the
    // "standard" and "branded" templates only (hero_banner has its own imageUrl).
    let richImageUrl: String?
    // Overrides the title/body text color on all three templates — unlike accentColorHex/
    // imageUrl/richImageUrl, not scoped to a single template.
    let textColor: String?
    let notificationTapType: String?
    let notificationTapAction1: String?
    let notificationTapAction2: String?
    // Carried through unchanged so trackNotificationInteraction can still populate its
    // existing campaign fields when they're present alongside the new template fields.
    let campaignId: String?
    let campaignName: String?
    let notificationType: String?
    let channel: String?
    let templateId: String?
    let actionId: String?
    let deepLink: String?
    // "photo_carousel" only — image URLs from the JSON-encoded `slides` string (or a real
    // array). Empty when missing or malformed; the views then fall back to standard.
    let slides: [String]
    // "countdown" / "countdown_bar" only. timer_end_at is epoch ms; timer_minutes is the fallback,
    // counted from when the push arrived (see timerEndDate(receivedAt:)).
    let timerEndAtMs: Double?
    let timerMinutes: Double?
    let timerColor: String?

    /// When the countdown ends: timer_end_at, else `receivedAt` + timer_minutes. Nil when neither
    /// is a usable number.
    func timerEndDate(receivedAt: Date) -> Date? {
        if let endAt = timerEndAtMs, endAt > 0 {
            // A value that looks like seconds rather than milliseconds is scaled up.
            return Date(timeIntervalSince1970: endAt < 1_000_000_000_000 ? endAt : endAt / 1000)
        }
        if let minutes = timerMinutes, minutes > 0 {
            return receivedAt.addingTimeInterval(minutes * 60)
        }
        return nil
    }

    // Never throws: anything that isn't a list of http(s) strings is dropped.
    static func parseSlides(_ raw: Any?) -> [String] {
        var items: [Any] = []
        if let array = raw as? [Any] {
            items = array
        } else if let string = raw as? String,
                  let data = string.data(using: .utf8),
                  let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] {
            items = array
        }
        let urls = items.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.lowercased().hasPrefix("https://") || $0.lowercased().hasPrefix("http://") }
        return Array(urls.prefix(maxSlides))
    }

    // timer_end_at / timer_minutes arrive as strings in the FCM data, but accept numbers too.
    private static func number(_ raw: Any?) -> Double? {
        if let n = raw as? NSNumber { return n.doubleValue }
        if let s = raw as? String { return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    static func from(userInfo: [AnyHashable: Any]) -> PushNotificationPayload? {
        func string(_ key: String) -> String? {
            (userInfo[key] as? String)?.isEmpty == false ? (userInfo[key] as? String) : nil
        }

        // The composer sends the description text as "content", not "body" -- "body" is kept as
        // a fallback for any already-scheduled campaigns/older backend versions still using the
        // old key.
        guard let title = string("title"), let body = string("content") ?? string("body") else { return nil }

        return PushNotificationPayload(
            // Normalized so "Branded"/"HERO_BANNER"/etc. from the composer still match —
            // same case-sensitivity bug found and fixed on Android.
            template: (string("template") ?? "standard").trimmingCharacters(in: .whitespaces).lowercased(),
            title: title,
            body: body,
            // bg_color/banner_url are the current composer field names;
            // accentColorHex/imageUrl kept as fallbacks for the same reason.
            accentColorHex: string("bg_color") ?? string("accentColorHex"),
            imageUrl: string("banner_url") ?? string("imageUrl"),
            // image_url used to be the branded large icon beside the text; branded no longer
            // has one — the composer now sends the rich image as image_url.
            richImageUrl: string("image_url"),
            textColor: string("text_color"),
            // Lowercased to match the native Android SDK, where a "Dismiss"/"DEEPLINK" case
            // variance from the backend shouldn't produce two different values downstream.
            notificationTapType: string("notification_tap_type")?.lowercased(),
            notificationTapAction1: string("notification_tap_action_1"),
            notificationTapAction2: string("notification_tap_action_2"),
            campaignId: string("campaign_id") ?? string("wynta_campaign_id"),
            campaignName: string("campaign_name"),
            notificationType: string("notification_type"),
            channel: string("channel"),
            templateId: string("template_id"),
            actionId: string("action_id"),
            deepLink: string("deep_link"),
            slides: parseSlides(userInfo["slides"]),
            timerEndAtMs: number(userInfo["timer_end_at"]),
            timerMinutes: number(userInfo["timer_minutes"]),
            timerColor: string("timer_color")
        )
    }
}
