import CryptoKit
import Foundation
import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler handler: @escaping (UNNotificationContent) -> Void) {
        guard let key = try? AlertPreviewKey.read(),
              let message = AlertPreview(userInfo: request.content.userInfo, key: key),
              let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            handler(request.content)
            return
        }
        content.title = message.title
        content.body = message.body
        content.userInfo.removeValue(forKey: "preview")
        handler(content)
    }
}

struct AlertPreview {
    private struct Details: Decodable {
        let actor: String
        let amount: Int64?
    }

    let title: String
    let body: String

    init?(userInfo: [AnyHashable: Any], key: SymmetricKey, locale: Locale = .current, bundle: Bundle = .main) {
        guard let kind = userInfo["type"] as? String,
              let target = userInfo["targetID"] as? String,
              let preview = userInfo["preview"] as? String,
              let combined = Data(base64Encoded: preview),
              let box = try? AES.GCM.SealedBox(combined: combined),
              let data = try? AES.GCM.open(box, using: key,
                                          authenticating: Data("spendie-preview:v1:\(kind):\(target)".utf8)),
              let details = try? JSONDecoder().decode(Details.self, from: data),
              !details.actor.isEmpty else { return nil }

        let actor = details.actor.prefix(1).uppercased(with: locale) + details.actor.dropFirst()

        switch kind {
        case "invitation":
            title = String(localized: "New sharing invitation", bundle: bundle, locale: locale)
            body = String(localized: "\(actor) invited you to share expenses.", bundle: bundle, locale: locale)
        case "shared_expense", "repayment":
            guard let cents = details.amount, cents > 0 else { return nil }
            let amount = (Decimal(cents) / 100).formatted(.currency(code: "EUR").locale(locale))
            if kind == "shared_expense" {
                title = String(localized: "New shared expense", bundle: bundle, locale: locale)
                body = String(localized: "\(actor) shared an expense of \(amount).", bundle: bundle, locale: locale)
            } else {
                title = String(localized: "Repayment recorded", bundle: bundle, locale: locale)
                body = String(localized: "\(actor) recorded a repayment of \(amount).", bundle: bundle, locale: locale)
            }
        default:
            return nil
        }
    }
}
