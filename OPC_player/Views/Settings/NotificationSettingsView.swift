//
//  NotificationSettingsView.swift
//  OPC_player
//
//  Settings ▸ Notifications: macOS notifications, sound and Dock badge
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct NotificationSettingsView: View {
    @AppStorage(NotificationPreferences.connectionLossKey) private var connectionLoss = false
    @AppStorage(NotificationPreferences.connectionLossDelayKey) private var lossDelay = NotificationPreferences.defaultLossDelay
    @AppStorage(NotificationPreferences.connectionRestoredKey) private var connectionRestored = true
    @AppStorage(NotificationPreferences.alarmsKey) private var alarms = false
    @AppStorage(NotificationPreferences.alarmMinSeverityKey) private var minSeverity = NotificationPreferences.defaultMinSeverity
    @AppStorage(NotificationPreferences.soundKey) private var sound = false
    @AppStorage(NotificationPreferences.dockBadgeKey) private var dockBadge = true
    @AppStorage(NotificationPreferences.serverShutdownKey) private var serverShutdown = true
    @AppStorage(PerformanceNotifier.preferenceKey) private var performanceLongRun = true
    @State private var isDenied = false

    private static let delayOptions = [0, 5, 10, 30, 60, 120, 300]
    private static let severityOptions = [1, 200, 400, 500, 600, 700, 800, 900, 1000]

    var body: some View {
        Form {
            Section {
                Toggle("Notify when a connection is lost", isOn: $connectionLoss)
                Picker("Only after the connection was down for", selection: $lossDelay) {
                    ForEach(Self.delayOptions, id: \.self) { seconds in
                        if seconds == 0 { Text("No delay").tag(0) } else { Text("\(seconds) s").tag(seconds) }
                    }
                }
                .disabled(!connectionLoss)
                Toggle("Notify when it is restored", isOn: $connectionRestored)
                    .disabled(!connectionLoss)
                Toggle("Notify when a server announces a shutdown", isOn: $serverShutdown)
            } header: {
                Text("Connections")
            } footer: {
                Text("Short drops that reconnect within the delay stay silent. Disconnecting on purpose never notifies. A shutdown announcement also shows a banner with a countdown in the main window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Notify about new alarms", isOn: $alarms)
                Picker("Minimum severity", selection: $minSeverity) {
                    ForEach(Self.severityOptions, id: \.self) { value in
                        Text(verbatim: "\(value)").tag(value)
                    }
                }
                .disabled(!alarms)
            } header: {
                Text("Alarms & Events")
            } footer: {
                Text("Conditions are announced once when they become active and unacknowledged; events without a condition when they arrive. Requires a running event monitor.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Long-run performance monitor ended", isOn: $performanceLongRun)
            } header: {
                Text("Performance Test")
            } footer: {
                Text("Notifies when a long-run monitor finishes or ends early while iOPCPlayer is in the background. Clicking the notification opens the Performance Test window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Attention") {
                Toggle("Play a sound", isOn: $sound)
                Toggle("Show a badge on the Dock icon", isOn: $dockBadge)
                Text("The badge counts unacknowledged alarms of all connections, or shows \"!\" while a connection is down.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if isDenied && (connectionLoss || alarms || serverShutdown || performanceLongRun) {
                Section {
                    Label("Notifications for iOPCPlayer are turned off in System Settings.", systemImage: "bell.slash")
                        .foregroundStyle(.orange)
                    Button("Open Notification Settings…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }

            Section {
                Text("Notifications are created on this Mac only; nothing is sent over the network.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
        // Permission is asked only when a notification is switched on.
        .onChange(of: connectionLoss) { _, on in if on { requestPermission() } }
        .onChange(of: alarms) { _, on in if on { requestPermission() } }
        .onChange(of: serverShutdown) { _, on in if on { requestPermission() } }
        .onChange(of: performanceLongRun) { _, on in if on { requestPermission() } }
        .task { isDenied = await NotificationPreferences.isAuthorizationDenied() }
    }

    private func requestPermission() {
        Task {
            let granted = await NotificationPreferences.requestAuthorization()
            let denied = await NotificationPreferences.isAuthorizationDenied()
            isDenied = !granted && denied
        }
    }
}
