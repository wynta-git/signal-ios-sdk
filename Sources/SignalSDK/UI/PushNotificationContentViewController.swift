import UIKit
import UserNotifications
import UserNotificationsUI

/// Reusable expanded-notification UI for a host app's own Notification Content Extension
/// target (`UNNotificationContentExtension`) — SwiftPM code cannot itself be an extension, so
/// the host app's extension target references this class directly as its
/// `NSExtensionPrincipalClass` (e.g. `SignalSDK.PushNotificationContentViewController`), with
/// the extension's Info.plist `UNNotificationExtensionCategory` set to
/// `SignalSDK.pushCategoryIdentifier` so iOS routes matching pushes here on expand.
///
/// Mirrors the composer's three templates, matching the Android SDK's final rendering:
///   - `standard`: plain title/body, no color, with an optional rich image above the text.
///   - `branded`: the whole card is filled with `accentColorHex`, rounded corners, with an
///     optional rich image above the text (no image beside the text).
///   - `hero_banner`: the image fills the card edge-to-edge at its own aspect ratio (no fixed
///     height, so it isn't cropped), with title/body overlaid in white directly at the bottom.
///   - `avatar` (placeholder id, see `PushNotificationPayload.templateAvatar`): a circular
///     avatar (banner_url, else image_url) on the left with the host app's icon badged on its corner, title/body
///     beside it. Falls back to `standard` when the avatar image is missing.
///   - `countdown` / `countdown_bar`: title/body with a live timer (HH:MM:SS) counting down to
///     timer_end_at, plus the optional rich image. `countdown_bar` has no bar yet.
///   - `photo_carousel`: the slide images, advancing by themselves every few seconds with page
///     dots, above title/body. Falls back to `standard` when fewer than two slides downloaded.
/// The collapsed banner is always OS-standard regardless of what's drawn here — only the
/// expanded/long-press view uses this UI, a platform constraint, not a bug.
open class PushNotificationContentViewController: UIViewController, UNNotificationContentExtension {

    // Matches the Android SDK's rounded-branded-card radius.
    private static let cardCornerRadius: CGFloat = 12
    // Wide marketing banners commonly run wider than 3:1 — a 120pt floor was forcing those
    // taller than their natural aspect ratio, and since scaleAspectFill fills both dimensions,
    // that extra height forced extra width to be cropped off the sides too (net effect: a
    // zoomed-in, hard-to-make-out image). Lowered so typical wide banners render closer to their
    // own aspect ratio instead of being stretched taller and cropped more.
    private static let minHeroHeight: CGFloat = 90
    private static let maxHeroHeight: CGFloat = 220
    // Rich image (standard/branded): inset inside the card, sized to its own aspect ratio,
    // capped so title/body still fit — same 160 cap as the Android layouts.
    private static let richImageInset: CGFloat = 12
    private static let richImageCornerRadius: CGFloat = 8
    private static let maxRichImageHeight: CGFloat = 160
    // Avatar template: same sizes as the Android layout (48 avatar, 20 badge).
    private static let avatarSize: CGFloat = 48
    private static let avatarBadgeSize: CGFloat = 20
    // Countdown: default timer color matches the CRM preview and the Android SDK.
    private static let defaultTimerColor = UIColor(red: 0xE5 / 255, green: 0x39 / 255, blue: 0x35 / 255, alpha: 1)
    // Carousel: slides are shown 2:1 (same as Android) and advance every 3 seconds.
    private static let slideAspect: CGFloat = 0.5
    private static let slideInterval: TimeInterval = 3

    private let imageView = UIImageView()
    private let richImageView = UIImageView()
    private let titleLabel = UILabel()
    private let bodyLabel = UILabel()
    private let avatarView = UIImageView()
    private let avatarBadgeView = UIImageView()
    private let timerLabel = UILabel()
    private let pageControl = UIPageControl()

    private var countdownTimer: Timer?
    private var carouselTimer: Timer?
    private var slideImages: [UIImage] = []
    private var slideIndex = 0

    private var imageHeightConstraint: NSLayoutConstraint!
    private var richImageTopConstraint: NSLayoutConstraint!
    private var richImageHeightConstraint: NSLayoutConstraint!
    private var textStackNormalConstraints: [NSLayoutConstraint] = []
    private var textStackOverlayConstraints: [NSLayoutConstraint] = []
    private var textStackAvatarConstraints: [NSLayoutConstraint] = []
    // Part of textStackNormalConstraints: text 12pt below the rich image.
    private var textStackBelowImageConstraint: NSLayoutConstraint!
    // "photo_carousel" only, in place of textStackBelowImageConstraint: text below the page dots.
    private var textStackBelowDotsConstraint: NSLayoutConstraint!

    override open func viewDidLoad() {
        super.viewDidLoad()
        view.layer.cornerRadius = Self.cardCornerRadius
        view.clipsToBounds = true
        buildLayout()
    }

    deinit {
        countdownTimer?.invalidate()
        carouselTimer?.invalidate()
    }

    // MARK: - UNNotificationContentExtension

    open func didReceive(_ notification: UNNotification) {
        let payload = PushNotificationPayload.from(userInfo: notification.request.content.userInfo)
        let template = payload?.template ?? "standard"

        titleLabel.text = payload?.title ?? notification.request.content.title
        bodyLabel.text  = payload?.body  ?? notification.request.content.body

        // Reset — didReceive can be called more than once for the same extension instance.
        view.backgroundColor = .clear
        imageView.image = nil
        richImageView.image = nil
        richImageView.isHidden = true
        richImageTopConstraint.constant = 0
        richImageHeightConstraint.constant = 0
        imageHeightConstraint.constant = 0
        titleLabel.textColor = .label
        bodyLabel.textColor = .secondaryLabel
        titleLabel.numberOfLines = 2
        bodyLabel.numberOfLines = 4
        avatarView.image = nil
        avatarView.isHidden = true
        avatarBadgeView.isHidden = true
        countdownTimer?.invalidate()
        countdownTimer = nil
        carouselTimer?.invalidate()
        carouselTimer = nil
        timerLabel.isHidden = true
        pageControl.isHidden = true
        slideImages = []
        NSLayoutConstraint.deactivate(textStackOverlayConstraints + textStackAvatarConstraints + [textStackBelowDotsConstraint])
        NSLayoutConstraint.activate(textStackNormalConstraints)

        switch template {
        case "branded":
            // Whole-card fill, not just a header strip — matches the composer mockup and the
            // Android SDK's rounded-branded-card fix (a colored header alone read as broken).
            if let hex = payload?.accentColorHex, let color = UIColor(hex: hex) {
                view.backgroundColor = color
            }
            // Fixed black, not .label/.secondaryLabel — those are dynamic system colors that
            // flip to white in dark mode, which reads as invisible against a light campaign-
            // chosen background. The card's own background color is picked independently of the
            // device's system theme, so its text can't rely on system-theme-aware colors either.
            titleLabel.textColor = .black
            bodyLabel.textColor = .black
            showRichImage(in: notification)

        case "hero_banner":
            guard let image = attachedImage(in: notification, identifier: "hero_image") else {
                break // silent fallback to plain layout, per spec — no image, nothing to show
            }
            imageView.image = image

            // Sized to the image's own aspect ratio (clamped) instead of a fixed height, so a
            // wide banner doesn't get center-cropped — same fix as the Android SDK's hero_banner
            // height handling. iOS can measure the real card width directly, unlike RemoteViews.
            let cardWidth = view.bounds.width > 0 ? view.bounds.width : 320
            let aspectHeight = image.size.height > 0 ? cardWidth * (image.size.height / image.size.width) : Self.minHeroHeight
            imageHeightConstraint.constant = min(max(aspectHeight, Self.minHeroHeight), Self.maxHeroHeight)

            titleLabel.textColor = .white
            bodyLabel.textColor = UIColor.white.withAlphaComponent(0.9)
            NSLayoutConstraint.deactivate(textStackNormalConstraints)
            NSLayoutConstraint.activate(textStackOverlayConstraints)

        case PushNotificationPayload.templateAvatar:
            guard let image = attachedImage(in: notification, identifier: "avatar_image") else {
                break // silent fallback to plain layout, same as hero_banner
            }
            avatarView.image = image
            avatarView.isHidden = false
            if let icon = Self.hostAppIcon {
                avatarBadgeView.image = icon
                avatarBadgeView.isHidden = false
            }
            titleLabel.numberOfLines = 1
            bodyLabel.numberOfLines = 2
            NSLayoutConstraint.deactivate(textStackNormalConstraints)
            NSLayoutConstraint.activate(textStackAvatarConstraints)

        case PushNotificationPayload.templateCountdown, PushNotificationPayload.templateCountdownBar:
            showRichImage(in: notification)
            // No usable timer_end_at/timer_minutes: shown as plain standard (no timer).
            if let payload, let endDate = payload.timerEndDate(receivedAt: notification.date) {
                let color = payload.timerColor.flatMap { UIColor(hex: $0) } ?? Self.defaultTimerColor
                startCountdown(to: endDate, color: color)
            }

        case PushNotificationPayload.templatePhotoCarousel:
            let slides = notification.request.content.attachments
                .filter { $0.identifier.hasPrefix("slide_") }
                .compactMap { attachedImage(in: notification, identifier: $0.identifier) }
                .filter { $0.size.width > 0 }
            if slides.count >= 2 {
                startCarousel(slides)
            } else if let only = slides.first {
                showImage(only, aspect: only.size.height / only.size.width) // one slide: shown like a rich image
            }

        default:
            showRichImage(in: notification) // "standard" — title/body, plus the rich image if any
        }

        // Applied after the per-template switch, unlike accentColorHex/imageUrl/richImageUrl,
        // so text_color overrides the default title/body color on all three templates rather
        // than being scoped to one.
        if let hex = payload?.textColor, let color = UIColor(hex: hex) {
            titleLabel.textColor = color
            bodyLabel.textColor = color
        }

        // Measured at the real card width — an unconstrained compressed-size fit lets the labels
        // lay out on one line and under-reports the height.
        let width = view.bounds.width > 0 ? view.bounds.width : 320
        preferredContentSize = CGSize(
            width: width,
            height: view.systemLayoutSizeFitting(
                CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            ).height
        )
    }

    // MARK: - Layout

    private func buildLayout() {
        imageView.translatesAutoresizingMaskIntoConstraints = false
        richImageView.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        bodyLabel.translatesAutoresizingMaskIntoConstraints = false

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true

        richImageView.contentMode = .scaleAspectFill
        richImageView.clipsToBounds = true
        richImageView.layer.cornerRadius = Self.richImageCornerRadius
        richImageView.isHidden = true

        titleLabel.font = .boldSystemFont(ofSize: 15)
        titleLabel.numberOfLines = 2

        bodyLabel.font = .systemFont(ofSize: 13)
        bodyLabel.numberOfLines = 4

        avatarView.translatesAutoresizingMaskIntoConstraints = false
        avatarView.contentMode = .scaleAspectFill
        avatarView.clipsToBounds = true
        avatarView.layer.cornerRadius = Self.avatarSize / 2
        avatarView.isHidden = true

        avatarBadgeView.translatesAutoresizingMaskIntoConstraints = false
        avatarBadgeView.contentMode = .scaleAspectFill
        avatarBadgeView.clipsToBounds = true
        avatarBadgeView.layer.cornerRadius = Self.avatarBadgeSize / 2
        avatarBadgeView.layer.borderWidth = 1.5
        avatarBadgeView.layer.borderColor = UIColor.white.cgColor
        avatarBadgeView.isHidden = true

        timerLabel.font = .monospacedDigitSystemFont(ofSize: 20, weight: .bold)
        timerLabel.textColor = Self.defaultTimerColor
        timerLabel.isHidden = true

        pageControl.translatesAutoresizingMaskIntoConstraints = false
        pageControl.isUserInteractionEnabled = false
        pageControl.hidesForSinglePage = true
        // Text colour, like the CRM preview's dots (dark, or white in dark mode).
        pageControl.pageIndicatorTintColor = UIColor.label.withAlphaComponent(0.3)
        pageControl.currentPageIndicatorTintColor = .label
        pageControl.isHidden = true

        let textStack = UIStackView(arrangedSubviews: [titleLabel, bodyLabel, timerLabel])
        textStack.axis = .vertical
        textStack.spacing = 4
        textStack.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(imageView)
        view.addSubview(richImageView)
        view.addSubview(textStack)
        view.addSubview(avatarView)
        view.addSubview(avatarBadgeView)
        view.addSubview(pageControl)

        imageHeightConstraint = imageView.heightAnchor.constraint(equalToConstant: 0)
        // Both 0 while there's no rich image, so the text sits exactly where it did before.
        richImageTopConstraint = richImageView.topAnchor.constraint(equalTo: imageView.bottomAnchor)
        richImageHeightConstraint = richImageView.heightAnchor.constraint(equalToConstant: 0)

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: view.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            imageHeightConstraint,

            richImageTopConstraint,
            richImageView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Self.richImageInset),
            richImageView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Self.richImageInset),
            richImageHeightConstraint,

            avatarView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            avatarView.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            avatarView.widthAnchor.constraint(equalToConstant: Self.avatarSize),
            avatarView.heightAnchor.constraint(equalToConstant: Self.avatarSize),

            avatarBadgeView.trailingAnchor.constraint(equalTo: avatarView.trailingAnchor, constant: 2),
            avatarBadgeView.bottomAnchor.constraint(equalTo: avatarView.bottomAnchor, constant: 2),
            avatarBadgeView.widthAnchor.constraint(equalToConstant: Self.avatarBadgeSize),
            avatarBadgeView.heightAnchor.constraint(equalToConstant: Self.avatarBadgeSize),

            // A row below the image, as in the CRM preview — not over it.
            pageControl.centerXAnchor.constraint(equalTo: richImageView.centerXAnchor),
            pageControl.topAnchor.constraint(equalTo: richImageView.bottomAnchor)
        ])

        textStackBelowImageConstraint = textStack.topAnchor.constraint(equalTo: richImageView.bottomAnchor, constant: 12)
        textStackBelowDotsConstraint = textStack.topAnchor.constraint(equalTo: pageControl.bottomAnchor)

        // "standard"/"branded" — text sits in normal document flow below the rich image
        // (zero-height when there isn't one).
        textStackNormalConstraints = [
            textStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            textStack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            textStackBelowImageConstraint,
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -16)
        ]

        // "hero_banner" — text overlays the bottom of the image instead of flowing below it.
        // The card's bottom is the image's bottom: without this, nothing ties the image to the
        // card's height, so the card was sized to the text alone and showed only a thin strip
        // of the banner (the image overflowed below and was clipped).
        textStackOverlayConstraints = [
            textStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            textStack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            view.bottomAnchor.constraint(equalTo: imageView.bottomAnchor),
            textStack.topAnchor.constraint(greaterThanOrEqualTo: imageView.topAnchor, constant: 12),
            textStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16)
        ]

        // "avatar" — text beside the avatar, vertically centered on it. The card is as tall as
        // whichever is taller (avatar or text) plus padding; the centering gives way when the
        // text is taller than the avatar.
        let textCenterOnAvatar = textStack.centerYAnchor.constraint(equalTo: avatarView.centerYAnchor)
        textCenterOnAvatar.priority = .defaultHigh
        textStackAvatarConstraints = [
            textStack.leadingAnchor.constraint(equalTo: avatarView.trailingAnchor, constant: 12),
            textStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            textStack.topAnchor.constraint(greaterThanOrEqualTo: view.topAnchor, constant: 12),
            textCenterOnAvatar,
            view.bottomAnchor.constraint(greaterThanOrEqualTo: avatarView.bottomAnchor, constant: 12),
            view.bottomAnchor.constraint(greaterThanOrEqualTo: textStack.bottomAnchor, constant: 12)
        ]

        NSLayoutConstraint.activate(textStackNormalConstraints)
    }

    // The host app's icon for the avatar badge. iOS has no Android-style small notification icon,
    // and this code runs inside the app's Content Extension, whose own bundle has no app icon —
    // so this reads the containing app's bundle (<App>.app/PlugIns/<Ext>.appex → <App>.app) and
    // loads its primary icon by name. Nil (badge hidden) if any step fails.
    private static let hostAppIcon: UIImage? = {
        let appBundleURL = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        guard let appBundle = Bundle(url: appBundleURL),
              let icons = appBundle.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String],
              let name = files.last
        else { return nil }
        return UIImage(named: name, in: appBundle, compatibleWith: nil)
    }()

    // Standard/branded rich image, attached by PushNotificationExtensionHelper. Missing
    // attachment (no image, or the download failed) leaves the plain title/body layout.
    private func showRichImage(in notification: UNNotification) {
        guard let image = attachedImage(in: notification, identifier: "rich_image"),
              image.size.width > 0 else { return }
        showImage(image, aspect: image.size.height / image.size.width)
    }

    // Shows `image` in the rich-image slot at `aspect` (height / width), capped at
    // maxRichImageHeight.
    private func showImage(_ image: UIImage, aspect: CGFloat) {
        richImageView.image = image
        richImageView.isHidden = false
        let cardWidth = view.bounds.width > 0 ? view.bounds.width : 320
        let width = cardWidth - 2 * Self.richImageInset
        richImageTopConstraint.constant = Self.richImageInset
        richImageHeightConstraint.constant = min(width * aspect, Self.maxRichImageHeight)
    }

    // Live HH:MM:SS countdown under the body, updated every second while the expanded view is
    // open. Stops at 00:00:00.
    private func startCountdown(to endDate: Date, color: UIColor) {
        timerLabel.textColor = color
        timerLabel.isHidden = false
        let update: () -> Bool = { [weak self] in
            let remaining = max(0, Int(endDate.timeIntervalSinceNow.rounded(.up)))
            self?.timerLabel.text = String(format: "%02d:%02d:%02d", remaining / 3600, (remaining % 3600) / 60, remaining % 60)
            return remaining > 0
        }
        guard update() else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { timer in
            if !update() { timer.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .common)
        countdownTimer = timer
    }

    // The slides in the rich-image slot at 2:1, cross-fading to the next every slideInterval,
    // with a row of page dots between the image and the text.
    private func startCarousel(_ slides: [UIImage]) {
        slideImages = slides
        slideIndex = 0
        showImage(slides[0], aspect: Self.slideAspect)
        pageControl.numberOfPages = slides.count
        pageControl.currentPage = 0
        pageControl.isHidden = false
        NSLayoutConstraint.deactivate([textStackBelowImageConstraint])
        NSLayoutConstraint.activate([textStackBelowDotsConstraint])
        let timer = Timer(timeInterval: Self.slideInterval, repeats: true) { [weak self] _ in
            guard let self, !self.slideImages.isEmpty else { return }
            self.slideIndex = (self.slideIndex + 1) % self.slideImages.count
            UIView.transition(with: self.richImageView, duration: 0.4, options: .transitionCrossDissolve) {
                self.richImageView.image = self.slideImages[self.slideIndex]
            }
            self.pageControl.currentPage = self.slideIndex
        }
        RunLoop.main.add(timer, forMode: .common)
        carouselTimer = timer
    }

    private func attachedImage(in notification: UNNotification, identifier: String) -> UIImage? {
        guard let attachment = notification.request.content.attachments.first(where: { $0.identifier == identifier }),
              attachment.url.startAccessingSecurityScopedResource() else { return nil }
        defer { attachment.url.stopAccessingSecurityScopedResource() }
        guard let data = try? Data(contentsOf: attachment.url) else { return nil }
        return UIImage(data: data)
    }
}

private extension UIColor {
    convenience init?(hex: String) {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        guard cleaned.count == 6, let rgb = UInt32(cleaned, radix: 16) else { return nil }
        self.init(
            red: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1
        )
    }
}
