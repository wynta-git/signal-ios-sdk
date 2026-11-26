import Foundation

/// Result of `SignalSDK.shared.linkTelegram(completion:)`.
///
/// `errorCode` when `success` is false:
/// - `not_initialized`         — `initSDK(config:)` hasn't been called.
/// - `no_identity`             — no user is set; call `setIdentity(_:)` first.
/// - `anonymous_identity`      — the current identity is the anonymous one; link after login.
/// - `telegram_not_configured` — this brand has no Telegram bot set up (HTTP 409).
/// - `user_not_found`          — this user was never identified on the backend (HTTP 404).
/// - `rate_limited`            — too many requests; try again shortly (HTTP 429).
/// - `http_error`              — any other HTTP error.
/// - `network_error`           — the request couldn't be made.
/// - `open_failed`             — the link was issued but iOS couldn't open it.
public struct TelegramLinkResult {
    /// True when a link was issued and handed to iOS to open.
    public let success: Bool
    /// The `https://t.me/<bot>?start=<token>` link that was opened (valid for 1 hour).
    public let url: String?
    /// The brand's Telegram bot username.
    public let botUsername: String?
    /// Machine-readable reason when `success` is false (see above).
    public let errorCode: String?
    /// Human-readable message (not for display to players as-is).
    public let error: String?

    public init(success: Bool, url: String? = nil, botUsername: String? = nil, errorCode: String? = nil, error: String? = nil) {
        self.success = success
        self.url = url
        self.botUsername = botUsername
        self.errorCode = errorCode
        self.error = error
    }
}
