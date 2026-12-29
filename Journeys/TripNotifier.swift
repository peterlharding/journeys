//
//  TripNotifier.swift
//  Journeys
//
//  The notification asking about a trip the app started by itself.
//

import UserNotifications

enum TripAnswer: Equatable {
    case keep
    case rename(String)
    case discard
}

/// A protocol so tests can answer for the user.
@MainActor
protocol TripPrompting: AnyObject {
    var onAnswer: ((TripAnswer, UUID) -> Void)? { get set }
    func requestAuthorization() async
    func prompt(journeyID: UUID, name: String)
    /// Takes the notification away once the trip is answered or over.
    func withdraw(journeyID: UUID)
}

@MainActor
final class TripNotifier: NSObject, TripPrompting, UNUserNotificationCenterDelegate {
    private enum Action {
        static let keep = "KEEP_TRIP"
        static let rename = "RENAME_TRIP"
        static let discard = "DISCARD_TRIP"
    }
    private static let category = "TRIP_STARTED"

    var onAnswer: ((TripAnswer, UUID) -> Void)?
    private let center = UNUserNotificationCenter.current()

    /// Must be created before launch finishes, to receive the answer that launched the app.
    override init() {
        super.init()
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.category, actions: [
                UNNotificationAction(identifier: Action.keep, title: "Keep"),
                UNTextInputNotificationAction(identifier: Action.rename, title: "Rename", options: [],
                                              textInputButtonTitle: "Save", textInputPlaceholder: "Journey name"),
                UNNotificationAction(identifier: Action.discard, title: "Discard", options: .destructive)
            ], intentIdentifiers: [])
        ])
    }

    func requestAuthorization() async {
        do {
            _ = try await center.requestAuthorization(options: [.alert, .sound])
        } catch {
            print("Could not ask to send notifications: \(error.localizedDescription)")
        }
    }

    func prompt(journeyID: UUID, name: String) {
        let content = UNMutableNotificationContent()
        content.title = "New trip started"
        content.body = "Recording “\(name)”. Hold to rename or discard it."
        content.sound = .default
        content.categoryIdentifier = Self.category
        center.add(UNNotificationRequest(identifier: journeyID.uuidString, content: content, trigger: nil)) { error in
            if let error { print("Could not show the trip notification: \(error.localizedDescription)") }
        }
    }

    func withdraw(journeyID: UUID) {
        center.removePendingNotificationRequests(withIdentifiers: [journeyID.uuidString])
        center.removeDeliveredNotifications(withIdentifiers: [journeyID.uuidString])
    }

    // MARK: - UNUserNotificationCenterDelegate

    // These use completion handlers, not the async forms: those can call UIKit's handler off the main
    // thread, which crashes the app when it is answered in the background.

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        DispatchQueue.main.async { completionHandler([.banner, .list, .sound]) }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let answer: TripAnswer?
        switch response.actionIdentifier {
        case Action.keep: answer = .keep
        case Action.rename: answer = .rename((response as? UNTextInputNotificationResponse)?.userText ?? "")
        case Action.discard: answer = .discard
        default: answer = nil // Tapped to open the app, which shows the same choices.
        }
        let id = UUID(uuidString: response.notification.request.identifier)
        DispatchQueue.main.async {
            if let answer, let id { self.onAnswer?(answer, id) }
            completionHandler()
        }
    }
}
