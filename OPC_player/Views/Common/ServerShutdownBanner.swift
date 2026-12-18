//
//  ServerShutdownBanner.swift
//  OPC_player
//
//  Banner with a countdown while the server announces a shutdown
//  (ServerStatus State / SecondsTillShutdown / ShutdownReason)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

/// Texts of a shutdown announcement, shared by the banner and the
/// notification (unit tested).
enum ServerShutdownText {
    /// Whole seconds left, nil when the server announced no countdown or the
    /// time has passed.
    static func secondsLeft(_ notice: ServerShutdownNotice, now: Date) -> Int? {
        guard notice.secondsTillShutdown > 0 else { return nil }
        let left = notice.shutdownAt.timeIntervalSince(now)
        guard left.isFinite, left > 0 else { return nil }
        return Int(left.rounded(.up))
    }

    /// "1:05" / "12:00" / "1:02:03"
    static func countdown(_ seconds: Int) -> String {
        let value = max(seconds, 0)
        let hours = value / 3600, minutes = value % 3600 / 60, rest = value % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest)
            : String(format: "%d:%02d", minutes, rest)
    }

    static func headline(serverName: String, notice: ServerShutdownNotice, now: Date) -> String {
        if let seconds = secondsLeft(notice, now: now) {
            return String(localized: "\(serverName) shuts down in \(countdown(seconds))")
        }
        return String(localized: "\(serverName) is shutting down")
    }

    /// Countdown and reason in one line (notification body).
    static func detail(_ notice: ServerShutdownNotice, now: Date) -> String {
        var parts: [String] = []
        if let seconds = secondsLeft(notice, now: now) {
            parts.append(String(localized: "Shutdown in \(countdown(seconds))"))
        } else {
            parts.append(String(localized: "The server is shutting down."))
        }
        let reason = notice.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        if !reason.isEmpty { parts.append(String(localized: "Reason: \(reason)")) }
        return parts.joined(separator: " · ")
    }
}

/// Whether the user hid the running announcement (unit tested): hiding lasts
/// until that announcement ends, the next one shows again.
struct ShutdownBannerDismissal: Equatable, Sendable {
    private(set) var isDismissed = false

    mutating func dismiss() { isDismissed = true }

    /// The countdown changes the notice every second; only its end (server
    /// running normally, new session, disconnect) re-arms the banner.
    mutating func noticeChanged(isActive: Bool) {
        if !isActive { isDismissed = false }
    }

    func isVisible(hasNotice: Bool) -> Bool { hasNotice && !isDismissed }
}

/// Shown above the content while the shown server announces a shutdown. It
/// stays during the reconnect that usually follows (the service keeps the
/// notice as the likely reason for the outage).
struct ServerShutdownBanner: View {
    let viewModel: MainViewModel
    let serverName: String
    @State private var dismissal = ShutdownBannerDismissal()

    var body: some View {
        // A real container, not a Group: a Group passes its modifiers to its
        // children, and with the banner hidden there is none, so the
        // onChange that re-arms it would not exist.
        VStack(spacing: 0) {
            if let notice = viewModel.serverShutdown, dismissal.isVisible(hasNotice: true) {
                content(notice)
            }
        }
        .onChange(of: viewModel.serverShutdown != nil) { _, active in
            dismissal.noticeChanged(isActive: active)
        }
    }

    private func content(_ notice: ServerShutdownNotice) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let headline = ServerShutdownText.headline(serverName: serverName, notice: notice, now: context.date)
            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.md) {
                Image(systemName: "power.circle.fill")
                    .foregroundStyle(Color.statusError)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: headline)
                        .font(.callout.weight(.semibold))
                        .monospacedDigit()
                    Text(verbatim: reasonLine(notice))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    dismissal.dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .help(Text("Hide this announcement"))
                .accessibilityLabel(Text("Hide shutdown announcement"))
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, DesignTokens.Spacing.sm)
            .background(Color.statusError.opacity(0.12))
            .overlay(alignment: .bottom) {
                Rectangle().fill(Color.statusError.opacity(0.3)).frame(height: 1)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: headline))
        }
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func reasonLine(_ notice: ServerShutdownNotice) -> String {
        let reason = notice.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        return reason.isEmpty
            ? String(localized: "The server announced a shutdown. Subscriptions are restored automatically when it is back.")
            : String(localized: "Reason: \(reason)")
    }
}
