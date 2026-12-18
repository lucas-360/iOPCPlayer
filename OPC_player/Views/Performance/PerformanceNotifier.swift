//
//  PerformanceNotifier.swift
//  OPC_player
//
//  Local notification when a long-run monitor ends while the app is in the
//  background (runs take hours; nobody watches the window)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import AppKit
import UserNotifications

/// Local notifications only: nothing leaves the Mac.
enum PerformanceNotifier {
    nonisolated static let preferenceKey = "notify.performanceLongRun"
    /// `AppNotifier.kindKey` value of these notifications.
    nonisolated static let category = "performance"

    /// On unless switched off in the long-run settings.
    nonisolated static var isEnabled: Bool {
        (UserDefaults.standard.object(forKey: preferenceKey) as? NSNumber)?.boolValue ?? true
    }

    struct Notice: Equatable, Sendable {
        let title: String
        let body: String
    }

    /// What to tell about an ended run; nil for benchmarks and for runs the
    /// user stopped (they know already).
    static func notice(mode: PerformanceTestModel.Mode, reason: PerformanceTestModel.EndReason,
                       serverName: String, duration: String, availability: Double, drops: Int,
                       errorRate: Double) -> Notice? {
        guard mode == .longRun else { return nil }
        let availabilityText = availability.formatted(.percent.precision(.fractionLength(0...2)))
        let errorText = errorRate.formatted(.percent.precision(.fractionLength(0...2)))
        switch reason {
        case .stopped:
            return nil
        case .completed:
            return Notice(title: String(localized: "Long-run monitor finished: \(serverName)"),
                          body: String(localized: "Ran for \(duration). Availability \(availabilityText), \(drops) drops, error rate \(errorText)."))
        case .disconnected:
            return Notice(title: String(localized: "Long-run monitor ended: \(serverName)"),
                          body: String(localized: "The connection was closed after \(duration)."))
        case .serverChanged:
            return Notice(title: String(localized: "Long-run monitor ended: \(serverName)"),
                          body: String(localized: "The connection switched to another server after \(duration)."))
        case .sessionFailed:
            return Notice(title: String(localized: "Long-run monitor ended: \(serverName)"),
                          body: String(localized: "The session failed after \(duration)."))
        }
    }

    /// Posts `notice` when the app is not frontmost and the user allows it;
    /// in front, the window shows the result anyway.
    static func postIfInBackground(_ notice: Notice) {
        guard isEnabled, !NSApp.isActive else { return }
        Task { await post(notice) }
    }

    private static func post(_ notice: Notice) async {
        let center = UNUserNotificationCenter.current()
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral: break
        default: return
        }
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.userInfo = [AppNotifier.kindKey: category]
        // Registered by AppNotifier with a Show action (opens the Performance Test window).
        content.categoryIdentifier = category
        if NotificationPreferences.sound { content.sound = .default }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try? await center.add(request)
    }

    /// Asks once (system prompt), when a long run starts or the switch is
    /// turned on: the end of a run is usually hours later, when asking is too late.
    static func requestAuthorizationIfNeeded() async {
        guard isEnabled else { return }
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
        _ = await NotificationPreferences.requestAuthorization()
    }
}
