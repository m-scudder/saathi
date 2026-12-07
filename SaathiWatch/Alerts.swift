import Foundation
import os
import RecorderCore
import UserNotifications
import WatchKit

/// "Recording stopped — tap to resume" notification + haptic.
@MainActor
enum Alerts {
    private static let presenter = ForegroundPresenter()

    static func configure() {
        let center = UNUserNotificationCenter.current()
        center.delegate = presenter
        Task {
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound])
                Log.alerts.info("Notification authorization granted=\(granted)")
            } catch {
                Log.alerts.error("Notification authorization failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    static func recordingStopped(reason: StopReason) {
        WKInterfaceDevice.current().play(.failure)

        let content = UNMutableNotificationContent()
        content.title = "Recording stopped"
        content.body = "Tap to resume. (\(reason.displayText))"
        content.sound = .default
        let request = UNNotificationRequest(identifier: "recording-stopped", content: content, trigger: nil)
        Task {
            do {
                try await UNUserNotificationCenter.current().add(request)
                Log.alerts.info("Posted stop notification (\(reason.rawValue, privacy: .public))")
            } catch {
                Log.alerts.error("Posting stop notification failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

/// Shows the banner even when the app is frontmost (the default is to hide it).
private final class ForegroundPresenter: NSObject, UNUserNotificationCenterDelegate, Sendable {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        // Tapping the notification simply opens the app; the user presses Start.
        Log.alerts.info("Stop notification opened")
    }
}

extension StopReason {
    var displayText: String {
        switch self {
        case .user: "Stopped"
        case .interruption: "Interrupted by another app or a call"
        case .routeChange: "Audio route changed"
        case .engineConfigurationChange: "Audio configuration changed"
        case .mediaServicesReset: "Audio services were reset"
        case .writeFailed: "Could not write audio"
        case .startFailed: "Could not start"
        case .recoveredAfterTermination: "App was terminated"
        }
    }
}
