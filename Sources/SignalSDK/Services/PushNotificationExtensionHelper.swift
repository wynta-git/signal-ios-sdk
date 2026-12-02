import Foundation
import UserNotifications

/// Reusable logic for a host app's own `UNNotificationServiceExtension` target — SwiftPM code
/// cannot itself *be* an extension, so this only does the mutation; the host app's extension
/// target is a thin shell that calls `populate(request:bestAttemptContent:contentHandler:)`
/// from `didReceive(_:withContentHandler:)`.
///
/// Downloads `imageUrl` for `hero_banner` pushes (or the rich image for `standard`/`branded`) and attaches it via `UNNotificationAttachment`
/// so both the default OS banner and the Content Extension (`PushNotificationContentViewController`)
/// can show it — the Content Extension reuses this attachment rather than downloading again.
///
/// Example host-app extension:
/// ```swift
/// import UserNotifications
/// import SignalSDK
///
/// class NotificationService: UNNotificationServiceExtension {
///     var contentHandler: ((UNNotificationContent) -> Void)?
///     var bestAttemptContent: UNMutableNotificationContent?
///
///     override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
///         self.contentHandler = contentHandler
///         bestAttemptContent = (request.content.mutableCopy() as? UNMutableNotificationContent)
///         guard let bestAttemptContent else { contentHandler(request.content); return }
///         PushNotificationExtensionHelper.populate(request: request, bestAttemptContent: bestAttemptContent, contentHandler: contentHandler)
///     }
///
///     override func serviceExtensionTimeWillExpire() {
///         if let contentHandler, let bestAttemptContent { contentHandler(bestAttemptContent) }
///     }
/// }
/// ```
public final class PushNotificationExtensionHelper {

    private static let imageTimeout: TimeInterval = 10
    // Guard against a misconfigured/huge image stalling the extension's ~30s time budget.
    private static let maxImageBytes = 5 * 1024 * 1024

    // Lets a host app's NSE route only Wynta campaign pushes here — e.g. one that also
    // integrates another vendor's rich-push SDK (MoEngage, etc.) on the same contentHandler
    // needs to know which pushes are ours *before* calling populate(), since a contentHandler
    // can only be invoked once: call this first, and only fall through to the other vendor's
    // handling when it returns false.
    public static func isSignalSDKPush(userInfo: [AnyHashable: Any]) -> Bool {
        PushNotificationPayload.from(userInfo: userInfo) != nil
    }

    public static func populate(
        request: UNNotificationRequest,
        bestAttemptContent: UNMutableNotificationContent,
        contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        // Route to the Content Extension regardless of template — its own didReceive(_:) falls
        // back to a plain title/body layout for "standard", so this is safe either way.
        bestAttemptContent.categoryIdentifier = SignalSDK.pushCategoryIdentifier

        guard
            let payload = PushNotificationPayload.from(userInfo: bestAttemptContent.userInfo)
        else {
            contentHandler(bestAttemptContent)
            return
        }

        // hero_banner's full-bleed image and the standard/branded rich image are the only
        // images the templates need — download whichever one this payload calls for here,
        // so the Content Extension can reuse the attachment instead of fetching it again.
        // (Attaching also gives the OS collapsed banner its thumbnail.)
        let (attachmentId, imageUrlString): (String, String?) = {
            switch payload.template {
            case "hero_banner": return ("hero_image", payload.imageUrl)
            case "standard", "branded": return ("rich_image", payload.richImageUrl)
            // The avatar template's circular avatar: banner_url (imageUrl here), else image_url.
            case PushNotificationPayload.templateAvatar: return ("avatar_image", payload.imageUrl ?? payload.richImageUrl)
            default: return ("", nil)
            }
        }()

        guard let imageUrlString, let url = URL(string: imageUrlString) else {
            contentHandler(bestAttemptContent)
            return
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = imageTimeout
        let session = URLSession(configuration: config)

        let task = session.downloadTask(with: url) { location, response, error in
            defer { contentHandler(bestAttemptContent) } // always call through, even on failure

            guard error == nil, let location else { return }
            if let httpResponse = response as? HTTPURLResponse {
                guard httpResponse.statusCode == 200, httpResponse.expectedContentLength <= Int64(maxImageBytes) else { return }
            }

            // downloadTask hands us a temp file that's deleted as soon as this closure returns —
            // copy it to our own temp location (with the right extension) before attaching.
            let fileExtension = (url.pathExtension.isEmpty ? "jpg" : url.pathExtension)
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(fileExtension)

            do {
                try FileManager.default.moveItem(at: location, to: destination)
                let attachment = try UNNotificationAttachment(identifier: attachmentId, url: destination, options: nil)
                bestAttemptContent.attachments = [attachment]
            } catch {
                Logger.error("PushNotificationExtensionHelper: attachment failed: \(error)")
            }
        }
        task.resume()
    }
}
