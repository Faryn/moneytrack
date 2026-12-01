import Foundation
import Observation
import UserNotifications
import UIKit

enum PushEnvironment: String, Encodable, Sendable {
    case development, production

    static var configured: Self? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "MoneyTrackPushEnvironment") as? String else { return nil }
        return Self(rawValue: value)
    }
}

enum SharedPushRoute: Equatable, Hashable, Sendable {
    case invitation(UUID)
    case expense(UUID)
    case repayment(UUID)

    init?(userInfo: [AnyHashable: Any]) {
        guard let kind = userInfo["type"] as? String,
              let target = userInfo["targetID"] as? String, let id = UUID(uuidString: target) else { return nil }
        switch kind {
        case "invitation": self = .invitation(id)
        case "shared_expense": self = .expense(id)
        case "repayment": self = .repayment(id)
        default: return nil
        }
    }

    func detail(in ledger: LedgerSnapshot) -> SharedPushDetail? {
        switch self {
        case .invitation:
            return nil
        case .expense(let id):
            return ledger.sharedExpenses.contains { $0.id == id && $0.status == "accepted" && !$0.deleted }
                ? .expense(id) : nil
        case .repayment(let id):
            return ledger.repayments.first { $0.id == id }.map { .person($0.connection) }
        }
    }
}

enum SharedPushDetail: Identifiable, Equatable {
    case expense(UUID)
    case person(SharingConnection)

    var id: UUID {
        switch self {
        case .expense(let id): id
        case .person(let connection): connection.id
        }
    }
}

@MainActor @Observable
final class SharedPushInbox {
    struct DeviceToken: Equatable, Sendable {
        let receipt = UUID()
        let value: String
    }

    static let shared = SharedPushInbox()
    var deviceToken: DeviceToken?
    var route: SharedPushRoute?
    var registrationFailed = false
}

final class SharedPushDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        SharedPushInbox.shared.registrationFailed = false
        SharedPushInbox.shared.deviceToken = .init(value: token.map { String(format: "%02x", $0) }.joined())
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        SharedPushInbox.shared.registrationFailed = true
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let route = SharedPushRoute(userInfo: response.notification.request.content.userInfo) else { return }
        await MainActor.run { SharedPushInbox.shared.route = route }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}
