# Changelog

All notable changes to the Signal iOS SDK are documented here.

## 1.8.10

- New `countdown` push template: a live timer counting down to `timer_end_at` (epoch ms; falls
  back to `timer_minutes` from receipt), in `timer_color`, under the title/body in the expanded
  notification. The Notification Service Extension adds an "Ends at <time>" subtitle so the
  collapsed banner shows the deadline. A push with no usable or already-passed end time shows
  as `standard`. `countdown_bar` is drawn as `countdown` for now (no bar yet).
- New `photo_carousel` push template: `slides` (2–5 image URLs) cross-fade every 3 seconds in
  the expanded notification, with page dots below the image. If fewer than 2 slides download
  it falls back to `standard` (a single slide is shown as the image).
- All new fields are optional; missing or malformed values never crash. Other templates are
  unchanged. Requires both extensions as described in INTEGRATION.md.

## 1.8.9

- No functional changes — same code as 1.8.8, rebuilt and released from the main development
  branch.

## 1.8.8

- New `avatar` push template: a circular avatar on the left with the host app's icon badged on
  its corner, and the title/body beside it — for alerts like "Riya is LIVE now". The avatar
  image comes from `banner_url` (`image_url` is accepted as a fallback). Shown by the Content
  Extension in the expanded notification; the collapsed banner shows the avatar as its
  thumbnail. Falls back to the `standard` layout when the image is missing or fails to
  download. Other templates are unchanged. See INTEGRATION.md §8.

## 1.8.7

- New `linkTelegram(completion:)`: links the logged-in player's account to the brand's Telegram
  bot. Requests a one-time link for the current identity (same user ID as `setIdentity`, same
  credentials) and opens it straight away — in Telegram, or Safari if it isn't installed. The
  player presses Start and the backend links the account. Returns a `TelegramLinkResult`
  (`success`, `url`, `botUsername`, `errorCode`, `error`); refuses with `anonymous_identity` /
  `no_identity` before login. See INTEGRATION.md.

## 1.8.6

- `setIdentity` now also sends `country` automatically: the ISO 3166-1 alpha-2 region from the
  phone's region setting (Settings → General → Language & Region), e.g. `IN`, with
  `country_source: "device_locale"`. Left out when there's no region. This is the region picked
  in Settings, not where the user actually is. An app-passed `country` still wins and is sent
  with `country_source: "app"`.

## 1.8.5

- `setIdentity` now sends two traits automatically: `timezone` (the device's IANA name, e.g.
  `Asia/Kolkata`, for local-time delivery) and `device_platform` (`IOS`, for push/test
  campaign target platforms). Pass your own value in `custom` to override, or list the key in
  `unsetTraits` to leave it out. `country` is still not auto-detected — pass it in `PlayerTraits`.
- Blocking (force-update) in-app popups: rendered with no close button, and a CTA tap keeps the
  popup marked visible, since visiting the App Store isn't the same as having updated.
- Fixed a custom event fired before the inbox finished loading (e.g. a host app's own
  `lobby_loaded` right after login) being permanently missed. It is now buffered and rechecked
  against each inbox refresh until it matches or 15s pass.

## 1.8.4

- In-app browser (`external_url` CTA): web pages keep loading in the web view as before;
  links a web view can't open (`itms-apps://`, `intent://`, `tel:`, `mailto:`, `upi:` ...) are
  now handed to iOS to open in the right app instead of failing.

## 1.8.3

- `hero_banner` expanded view (long-press): fixed the card showing only a thin strip of the
  banner. The image wasn't tied to the card's bottom, so the card was sized to the overlaid
  text alone; it's now sized to the image at its own aspect ratio, matching Android.
- Expanded height is measured at the real card width, so a multi-line title/body isn't
  under-measured on any template.

## 1.8.2

- Push `standard` and `branded` templates: rich image support. `image_url` is downloaded by
  the Notification Service Extension (`PushNotificationExtensionHelper`) and shown full width
  above the title/body in the expanded Content Extension UI; the OS collapsed banner shows it
  as a thumbnail. No image (or a failed download) leaves the plain title/body layout.
- `branded` no longer shows an image beside the text — `image_url` is now the rich image.

## 1.8.1

- Removed `showTestInAppMessage` — it was always a dev-only bypass (skips inbox fetch/trigger
  matching entirely) for testing in-app templates ahead of backend support. Real in-app messages
  are driven by backend `trigger_type`/`target_screens`/`target_events` config, evaluated
  automatically by `trackScreen()`/`sendEvent()` against the cached inbox.

## 1.8.0

- Title size increased 17pt -> 21pt, body size 15pt -> 18pt.
- Title->body spacing +20pt (10 -> 30), body->button spacing +20pt (18 -> 38) — shared across
  `full_screen` and `pop_ups`/`bubble`.

## 1.7.12

- `bubble`: fixed sitting flush against the home indicator safe area instead of floating above
  it — position now accounts for `window.safeAreaInsets.bottom`.
- `bubble`: base floating margin increased from 24pt to 28pt.
- `bubble`: image height increased from 100pt to 120pt (was cropping too tight).

## 1.7.11

- `full_screen`: when there's no image, the title/body/CTA block is now anchored near the top
  (below the close button) instead of being vertically centered, which previously left a large
  empty gap above the title.
- `full_screen`: image height reduced from 45% to 35% of screen height.
- Widened title→body and body→button spacing across `full_screen` and `pop_ups`/`bubble`.
- Body text size increased from 14pt to 15pt.
- A CTA whose label is empty (not nil) is no longer rendered, matching the existing nil-label
  behavior — applies to both `showTestInAppMessage` and the shared renderer.

## 1.7.10

- `showTestInAppMessage` now supports a second (secondary) CTA button — disabled by default,
  pass `secondCtaLabel` (plus `secondCtaAction`/`secondCtaValue`/`secondCtaBackgroundColor`) to
  enable it. Matches the renderer's existing generic multi-CTA support.

## 1.7.9

- Added in-app message templates: `template_type` now selects `full_screen` (covers the whole
  screen), `pop_ups` (centered card over a dim scrim), or `bubble` (small card anchored to the
  bottom, no scrim) — each showing image/title/body/CTA row only when present in the payload.
  Any other/missing `template_type` falls back to the original fixed image-card layout, so
  already-scheduled campaigns keep rendering unchanged.
- Added `InAppActionHandler` / `SignalSDK.shared.setInAppActionListener(_:)` — the host app
  registers this to receive in-app CTA taps whose action is `deep_link`, since the SDK has no
  knowledge of the app's internal navigation. `external_url` CTAs continue to open in the SDK's
  own in-app browser; `dismiss` just closes.
- Added `SignalSDK.shared.showTestInAppMessage(...)` — a temporary testing aid that renders a
  test in-app message directly, bypassing inbox fetch/trigger matching, for verifying the new
  templates ahead of backend support for the new payload fields.

## 1.7.8

- Removed the dark gradient scrim behind `hero_banner`'s overlaid title/body text in the
  expanded Content Extension UI — text now sits directly on the image with no background
  treatment.

## 1.7.7

- `notification_tap_type` is now lowercased at parse time and wherever it's read for analytics
  (`SignalSDK.trackNotificationInteraction`), matching the native Android SDK's normalization.
  Previously a backend-sent `"Deeplink"`/`"DEEPLINK"` would pass through with its original
  casing on iOS while Android always normalized to `"deeplink"`.

## 1.7.6

- Added `text_color` to the push template payload contract: overrides the title/body text
  color in the expanded Content Extension UI on all three templates (`standard`/`branded`/
  `hero_banner`), unlike `bg_color`/`image_url`/`banner_url` which are each scoped to one
  template. Ignored if invalid or absent, in which case each template's default color applies.

## 1.7.5

- Custom push notification templates (`standard`/`branded`/`hero_banner`) now read the
  campaign composer's current field names: body text as `content` (was `body`), Branded's
  accent color as `bg_color` (was `accentColorHex`), Branded's icon as `image_url` (was
  `largeIconUrl`), and Hero Banner's image as `banner_url` (was `imageUrl`). The old field
  names are still accepted as a fallback for already-scheduled campaigns.

## 1.3.0

- Fixed the in-app popup's close button not registering taps on part of
  its visible area. It was a subview of the image card, positioned half
  above the card's own bounds — UIKit's default hitTest rejects touches
  outside a view's own bounds before checking subviews, so only the
  bottom half of the button actually worked. Now a sibling of the card
  with its own entrance animation, matching the Android port.

## 1.2.0

- Added in-app notification support: inbox fetch/cache, a trigger engine
  (`on_session_start`, `on_screen_load`, `on_custom_event`), and native
  popup + web-view overlay rendering (`InAppPopupWindow`, `InAppWebViewWindow`).
- Added `SignalSDK.shared.trackScreen(_:)` for screen-load triggers.
- Version bumped to match the Android SDK (`1.2.0`) for cross-platform parity.

## 1.0.0

- Initial public release: identity management, custom event tracking, and
  automatic lifecycle events (foreground, background, session).
