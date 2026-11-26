import Foundation

/// Requests a Telegram link token: POST {baseUrl}/events/telegram/link-token.
internal final class TelegramService {

    private static let timeoutInterval: TimeInterval = 10

    func requestLinkToken(
        userId: String,
        clientId: String,
        clientSecret: String,
        baseUrl: String,
        completion: @escaping (TelegramLinkResult) -> Void
    ) {
        let linkUrl = "\(baseUrl)/events/telegram/link-token"
        guard let url = URL(string: linkUrl),
              let bodyData = try? JSONSerialization.data(withJSONObject: ["user_id": userId]) else {
            completion(TelegramLinkResult(success: false, errorCode: "http_error", error: "Invalid request")); return
        }
        let requestBody = String(data: bodyData, encoding: .utf8)

        var req = URLRequest(url: url, timeoutInterval: Self.timeoutInterval)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(clientId,     forHTTPHeaderField: "X-Client-Id")
        req.setValue(clientSecret, forHTTPHeaderField: "X-Client-Secret")
        req.httpBody = bodyData

        Logger.log("linkTelegram → POST \(linkUrl)")

        URLSession.shared.dataTask(with: req) { data, response, error in
            if let error = error {
                Logger.error("linkTelegram failed: \(error.localizedDescription)")
                ApiLogger.fire(url: linkUrl, method: "POST", requestBody: requestBody, responseStatus: nil, responseBody: nil)
                completion(TelegramLinkResult(success: false, errorCode: "network_error", error: error.localizedDescription)); return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let responseBody = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            Logger.log("linkTelegram ← \(status) | \(linkUrl)")
            ApiLogger.fire(url: linkUrl, method: "POST", requestBody: requestBody, responseStatus: status, responseBody: responseBody)

            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            if (200...299).contains(status) {
                guard let link = json?["url"] as? String, !link.isEmpty else {
                    completion(TelegramLinkResult(success: false, errorCode: "http_error", error: "Response had no url")); return
                }
                completion(TelegramLinkResult(success: true, url: link, botUsername: json?["bot_username"] as? String))
            } else {
                completion(Self.failure(status: status, json: json, responseBody: responseBody))
            }
        }.resume()
    }

    // Backend errors look like {"detail": {"code": "...", "message": "..."}}.
    private static func failure(status: Int, json: [String: Any]?, responseBody: String) -> TelegramLinkResult {
        let detail = json?["detail"] as? [String: Any]
        let backendCode = detail?["code"] as? String
        let message = (detail?["message"] as? String) ?? "HTTP \(status): \(responseBody)"
        let code: String
        if backendCode == "telegram_not_configured" || backendCode == "user_not_found" {
            code = backendCode!
        } else if status == 409 {
            code = "telegram_not_configured"
        } else if status == 404 {
            code = "user_not_found"
        } else if status == 429 {
            code = "rate_limited"
        } else {
            code = "http_error"
        }
        return TelegramLinkResult(success: false, errorCode: code, error: message)
    }
}
