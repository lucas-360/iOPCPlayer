//
//  ReconnectBanner.swift
//  OPC_player
//
//  Non-modal banner while the automatic reconnect runs: the live views stay,
//  values are marked stale, Retry Now and Disconnect are at hand
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

/// Texts of the reconnect state, shared by banner, sidebar and status bar.
enum ReconnectText {
    /// "Reconnecting… attempt 3"
    static func attempt(_ attempt: Int) -> String {
        attempt > 0 ? String(localized: "Reconnecting… attempt \(attempt)") : String(localized: "Reconnecting…")
    }

    /// "next try in 12 s" / "trying now"
    static func nextTry(_ date: Date?, now: Date) -> String? {
        guard let date else { return nil }
        let seconds = Int(date.timeIntervalSince(now).rounded(.up))
        return seconds > 0 ? String(localized: "next try in \(seconds) s") : String(localized: "trying now")
    }

    /// Status text after the automatic reconnect gave up.
    static var stopped: String { String(localized: "Automatic reconnect stopped") }

    /// "values stale since 14:02:11"
    static func staleSince(_ date: Date?) -> String? {
        guard let date else { return nil }
        return String(localized: "values stale since \(date.formatted(date: .omitted, time: .standard))")
    }
}

/// Shown while the automatic reconnect runs and after it stopped on a
/// permanent error (the client and its subscriptions are kept until the user
/// retries or disconnects).
struct ReconnectBanner: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(NavigationState.self) private var navigationState
    @Environment(ConnectionPool.self) private var pool

    var body: some View {
        let stopped = AttentionRules.reconnectStopped(viewModel)
        let tint = stopped ? Color.statusError : Color.statusConnecting
        // The countdown ticks only while the banner is shown.
        TimelineView(.periodic(from: .now, by: 1)) { context in
            // Buttons beside the text where there is room, below it in narrow
            // windows; the text column's ideal width is bounded so a long
            // German headline wraps instead of widening the window.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.md) {
                    icon(stopped: stopped, tint: tint)
                    texts(now: context.date, stopped: stopped)
                        .frame(minWidth: 0, idealWidth: Self.textIdealWidth, maxWidth: .infinity, alignment: .leading)
                    buttons(stopped: stopped)
                }
                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.md) {
                    icon(stopped: stopped, tint: tint)
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                        texts(now: context.date, stopped: stopped)
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            buttons(stopped: stopped)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, DesignTokens.Spacing.sm)
            .background(tint.opacity(0.12))
            .overlay(alignment: .bottom) {
                Rectangle().fill(tint.opacity(0.3)).frame(height: 1)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: headline(now: context.date, stopped: stopped)))
        }
    }

    /// Width the text column asks for before it wraps.
    private static let textIdealWidth: CGFloat = 340

    private func icon(stopped: Bool, tint: Color) -> some View {
        Image(systemName: stopped ? "exclamationmark.triangle.fill" : "arrow.triangle.2.circlepath")
            .foregroundStyle(tint)
            .accessibilityHidden(true)
    }

    private func texts(now: Date, stopped: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: headline(now: now, stopped: stopped))
                .font(.callout.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            if let error = viewModel.lastReconnectError, !error.isEmpty {
                Text(verbatim: error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            if viewModel.pendingRestoreCount > 0 {
                Text("\(viewModel.pendingRestoreCount) items wait to be restored")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func buttons(stopped: Bool) -> some View {
        Button(String(localized: "Retry Now")) {
            // A secure reconnect stopped on the certificate opens the
            // connection dialog instead of retrying with the old trust.
            ConnectionActions.reconnect(viewModel, pool: pool, navigationState: navigationState)
        }
        .controlSize(.small)
        .fixedSize()
        .help(stopped ? Text("Try to reconnect again; the subscriptions are kept")
                      : Text("Try to reconnect at once instead of waiting"))

        Button(String(localized: "connection.disconnect")) {
            ConnectionActions.disconnect(viewModel, pool: pool, navigationState: navigationState)
        }
        .controlSize(.small)
        .fixedSize()
    }

    private func headline(now: Date, stopped: Bool) -> String {
        let name = ServerNaming.displayName(for: viewModel, in: pool)
        var parts = [String(localized: "Connection to \(name) interrupted")]
        if stopped {
            parts.append(ReconnectText.stopped)
        } else {
            parts.append(ReconnectText.attempt(viewModel.reconnectAttempts))
            if let next = ReconnectText.nextTry(viewModel.nextReconnectAt, now: now) { parts.append(next) }
        }
        if let stale = ReconnectText.staleSince(viewModel.disconnectedSince) { parts.append(stale) }
        return parts.joined(separator: " · ")
    }
}
