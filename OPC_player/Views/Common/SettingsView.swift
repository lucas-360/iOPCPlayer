//
//  SettingsView.swift
//  OPC_player
//
//  Application settings view
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct SettingsView: View {
    // Keys, types and defaults must match AppSettings (Core/AppSettings.swift).
    // Auto-reconnect is always on, and the application name/URI are fixed by
    // the client certificate, so neither is offered here.
    @AppStorage("defaultServerUrl") private var defaultServerUrl: String = "opc.tcp://localhost:4840"
    @AppStorage("defaultPublishingInterval") private var defaultPublishingInterval: Double = 500
    @AppStorage("defaultSamplingInterval") private var defaultSamplingInterval: Double = 250
    @AppStorage("maxRecentChanges") private var maxRecentChanges: Int = 100
    @AppStorage("showTimestamps") private var showTimestamps: Bool = true
    @AppStorage("connectTimeout") private var connectTimeout: Int = 5000
    @AppStorage("requestTimeout") private var requestTimeout: Int = 10000
    @AppStorage("sessionTimeout") private var sessionTimeout: Int = 1200000
    @AppStorage("defaultQueueSize") private var defaultQueueSize: Int = 1
    @AppStorage("preferredSecurityPolicy") private var preferredSecurityPolicy: String = "Basic256Sha256"
    @AppStorage("appearance") private var appearance: AppAppearance = .system
    @AppStorage(MonitorDensity.storageKey) private var monitorDensity: MonitorDensity = .standard
    @AppStorage(MonitorDensity.hidesSparklinesKey) private var compactHidesSparklines = false
    @AppStorage(ConnectionActions.skipConfirmationKey) private var skipDisconnectConfirmation = false
    @AppStorage(ConnectionActions.connectLastServerAtLaunchKey) private var connectLastServerAtLaunch = false
    @AppStorage(ConnectionActions.connectAutomaticallyAtLaunchKey) private var connectAutomaticallyAtLaunch = false
    @AppStorage(EventLogStore.sizeKey) private var eventLogSize = EventLogStore.defaultSize
    @AppStorage(EventLogStore.attentionSeverityKey) private var attentionSeverity = 0
    @AppStorage(NodeSetDocumentGuard.asksBeforeSavingWithErrorsKey) private var asksBeforeSavingNodeSetWithErrors = true
    /// Last tab, kept across launches.
    @AppStorage("settings.selectedTab") private var selectedTab = "general"
    @State private var confirmReset = false
    @State private var showCertificates = false

    var body: some View {
        TabView(selection: $selectedTab) {
            generalSettings
                .tabItem {
                    Label("General", systemImage: "gear")
                }
                .tag("general")

            connectionSettings
                .tabItem {
                    Label("Connection", systemImage: "network")
                }
                .tag("connection")

            monitoringSettings
                .tabItem {
                    Label("Monitoring", systemImage: "chart.line.uptrend.xyaxis")
                }
                .tag("monitoring")

            NotificationSettingsView()
                .tabItem {
                    Label("Notifications", systemImage: "bell.badge")
                }
                .tag("notifications")

            HistorySettingsView()
                .tabItem {
                    Label("History", systemImage: "clock.arrow.circlepath")
                }
                .tag("history")

            securitySettings
                .tabItem {
                    Label("Security", systemImage: "lock.shield")
                }
                .tag("security")
        }
        .frame(minWidth: 560, minHeight: 460)
        .sheet(isPresented: $showCertificates) {
            CertificateManagementView()
        }
    }

    // General Settings

    private var generalSettings: some View {
        Form {
            Section("Default Server") {
                TextField("Server URL", text: $defaultServerUrl)
                    .textFieldStyle(.roundedBorder)

                if let problem = serverUrlProblem {
                    Text(verbatim: problem)
                        .font(.caption)
                        .foregroundStyle(Color.statusError)
                }

                Text("Pre-fills the server URL when you open the connection dialog.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Appearance") {
                Picker("Theme", selection: $appearance) {
                    ForEach(AppAppearance.allCases) { theme in
                        Label(theme.title, systemImage: theme.systemImage).tag(theme)
                    }
                }
                .pickerStyle(.segmented)

                Text("Applies to all iOPCPlayer windows. System uses the macOS setting.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Layout") {
                Picker("Density", selection: $monitorDensity) {
                    ForEach(MonitorDensity.allCases) { option in
                        Label(option.label, systemImage: option.icon).tag(option)
                    }
                }
                .pickerStyle(.segmented)

                Toggle("Hide sparklines in the compact layout", isOn: $compactHidesSparklines)
                    .disabled(!monitorDensity.isCompact)

                Text("Compact fits more items into the Data Monitor and the Node Browser: smaller rows, more card columns and single-line table rows. Also available in the Data Monitor toolbar.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Data Monitor") {
                Toggle("Show timestamps in the Data Monitor", isOn: $showTimestamps)

                Text("Initial setting when the Data Monitor first opens; the clock button there still toggles it for the rest of the session.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                // Value next to its stepper, right-aligned like the pickers.
                // VoiceOver reads the value with the stepper, so it hears the
                // new number after each step; the visible copy stays silent.
                LabeledContent("Recent changes kept in memory") {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Text(verbatim: "\(maxRecentChanges)").monospacedDigit()
                            .accessibilityHidden(true)
                        Stepper("Recent changes kept in memory", value: $maxRecentChanges,
                                in: SettingsLimits.recentChanges, step: 10)
                            .labelsHidden()
                            .accessibilityValue(Text(verbatim: "\(maxRecentChanges)"))
                    }
                }

                // The Event Log takes every event batch whole (latestEvents),
                // so this cap concerns data changes only.
                Text("Number of recent data changes kept per connection for the Data Monitor's change list. Events have their own Event Log size (Settings ▸ Monitoring).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("NodeSet Editor") {
                Toggle("Ask before saving a NodeSet with validation errors", isOn: $asksBeforeSavingNodeSetWithErrors)

                Text("Turn this on again after choosing \"Don't ask again\" in the save question.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Button("Restore Defaults…") { confirmReset = true }
                    Spacer()
                    HelpLink(topic: .settings)
                }
            } footer: {
                Text("Resets server, timeout, subscription and monitored item defaults. Appearance, notifications and history settings stay.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .confirmationDialog("Restore the default settings?", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("Restore Defaults", role: .destructive, action: restoreDefaults)
                Button("Cancel", role: .cancel) {}
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private var serverUrlProblem: String? {
        let url = defaultServerUrl.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else { return nil }
        do {
            try OPCUAService.validateEndpointUrl(url)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func restoreDefaults() {
        for key in SettingsLimits.resettableKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
        defaultServerUrl = "opc.tcp://localhost:4840"
        defaultPublishingInterval = 500
        defaultSamplingInterval = 250
        maxRecentChanges = 100
        showTimestamps = true
        connectTimeout = 5000
        requestTimeout = 10000
        sessionTimeout = 1_200_000
        defaultQueueSize = 1
        preferredSecurityPolicy = "Basic256Sha256"
        skipDisconnectConfirmation = false
    }

    // Connection Settings

    private var connectionSettings: some View {
        Form {
            Section("Timeouts") {
                BoundedNumberField(title: "Connect Timeout", value: $connectTimeout.asDouble,
                                   range: SettingsLimits.connectTimeout)
                BoundedNumberField(title: "Request Timeout", value: $requestTimeout.asDouble,
                                   range: SettingsLimits.requestTimeout)
                BoundedNumberField(title: "Session Timeout", value: $sessionTimeout.asDouble,
                                   range: SettingsLimits.sessionTimeout)

                Text("Used for new connections; the connection dialog starts with these values. An active session keeps its timeouts until you reconnect. A shorter session timeout frees server sessions sooner after a crash.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Disconnecting") {
                Toggle("Ask before disconnecting ends subscriptions or a recording",
                       isOn: Binding(get: { !skipDisconnectConfirmation }, set: { skipDisconnectConfirmation = !$0 }))
            }

            Section {
                Toggle("Connect to the last server at launch", isOn: $connectLastServerAtLaunch)
                Toggle("Connect without confirmation when no input is needed", isOn: $connectAutomaticallyAtLaunch)
                    .disabled(!connectLastServerAtLaunch)
            } header: {
                Text("Launch")
            } footer: {
                Text("Opens the connection dialog with the last server's settings when iOPCPlayer starts; press Connect to confirm. A password is filled in only if you chose to remember it in the Keychain. Without confirmation, the dialog connects by itself only for anonymous logins or a password remembered in the Keychain, and only without security or with a server certificate you trusted before.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            WorkspaceSettingsSection()
        }
        .formStyle(.grouped)
        .padding()
    }

    // Monitoring Settings

    private var monitoringSettings: some View {
        Form {
            Section("Subscription Defaults") {
                BoundedNumberField(title: "Publishing Interval", value: $defaultPublishingInterval,
                                   range: SettingsLimits.publishingInterval)

                Text("Used for new subscriptions, also the ones created automatically. Existing subscriptions keep their interval.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Monitored Item Defaults") {
                BoundedNumberField(title: "Sampling Interval", value: $defaultSamplingInterval,
                                   range: SettingsLimits.samplingInterval)

                LabeledContent("Queue Size") {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Text(verbatim: "\(defaultQueueSize)").monospacedDigit()
                            .accessibilityHidden(true)
                        Stepper("Queue Size", value: $defaultQueueSize, in: SettingsLimits.queueSize)
                            .labelsHidden()
                            .accessibilityValue(Text(verbatim: "\(defaultQueueSize)"))
                    }
                }

                Text("Used for newly created Monitored Items. Items that are already monitored keep their values. A sampling interval of 0 asks for the fastest rate the server supports.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Events") {
                Picker("Event Log Size", selection: $eventLogSize) {
                    ForEach(EventLogStore.sizeChoices, id: \.self) { size in
                        Text(verbatim: size.formatted()).tag(size)
                    }
                }

                Picker("Bounce the Dock icon for events with severity", selection: $attentionSeverity) {
                    ForEach(EventLogStore.attentionChoices, id: \.self) { severity in
                        if severity == 0 {
                            Text("Off").tag(0)
                        } else {
                            Text(verbatim: "≥ \(severity)").tag(severity)
                        }
                    }
                }

                Text("Events kept per connection in the Event Log; older ones are dropped first. The Dock icon bounces only while iOPCPlayer is in the background. Both are also in the Events toolbar menu.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    // Security Settings

    private var securitySettings: some View {
        Form {
            Section("Application Certificate") {
                Label("Secure connections (Sign and Sign & Encrypt) are supported.", systemImage: "checkmark.shield")

                Text("On the first secure connection, the app automatically creates its own client certificate. No manual setup is required.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("The application name and application URI are fixed and embedded in this client certificate, so they can't be changed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button("Manage Certificates…") { showCertificates = true }
                    .help("View, export, renew or import the client certificate and review trusted servers")
            }

            Section("Server Trust") {
                Label("Unknown server certificates prompt for confirmation before connecting.", systemImage: "questionmark.app")

                Label("Trusted certificates are pinned by their SHA-256 fingerprint.", systemImage: "lock.shield")

                Text("To review or remove trusted certificates, choose Connection ▸ Certificates….")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Security Policy") {
                Picker("Preferred Policy", selection: $preferredSecurityPolicy) {
                    Text("None").tag("None")
                    Text(verbatim: "Basic256Sha256").tag("Basic256Sha256")
                    Text(verbatim: "Aes128-Sha256-RsaOaep").tag("Aes128")
                    Text(verbatim: "Aes256-Sha256-RsaPss").tag("Aes256")
                }

                Text("After discovering endpoints, the connection dialog preselects an endpoint with this policy if the server offers one.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

// Appearance

enum AppAppearance: String, CaseIterable, Identifiable, Codable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return String(localized: "appearance.system")
        case .light:  return String(localized: "appearance.light")
        case .dark:   return String(localized: "appearance.dark")
        }
    }

    var systemImage: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

#Preview {
    SettingsView()
}
