//
//  ServerInfoView.swift
//  OPC_player
//
//  Detailed server information view showing OPC UA capabilities
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct ServerInfoView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(NavigationState.self) private var navigationState
    @Environment(ConnectionPool.self) private var pool
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab = 0
    @State private var showCommunicationLog = false

    /// The endpoint of the live session: the discovered one, or for a typed
    /// URL the server's endpoint with the session's security settings.
    private var currentEndpoint: OPCUAEndpoint? {
        if let selected = viewModel.selectedEndpoint { return selected }
        let config = viewModel.configuration
        return viewModel.serverInfo?.endpoints.first {
            $0.securityMode == config.securityMode && $0.securityPolicyUri == config.securityPolicy
        }
    }

    private var securityModeName: String {
        (currentEndpoint?.securityMode ?? viewModel.configuration.securityMode).displayName
    }

    private var securityPolicyName: String {
        currentEndpoint?.securityPolicyName
            ?? viewModel.configuration.securityPolicy.components(separatedBy: "#").last
            ?? viewModel.configuration.securityPolicy
    }

    var body: some View {
        VStack(spacing: 0) {
            headerView

            Divider()

            // Tab content
            TabView(selection: $selectedTab) {
                overviewTab
                    .tabItem { Label("Overview", systemImage: "info.circle") }
                    .tag(0)

                endpointsTab
                    .tabItem { Label("Endpoints", systemImage: "link") }
                    .tag(1)

                namespacesTab
                    .tabItem { Label("Namespaces", systemImage: "list.number") }
                    .tag(2)

                capabilitiesTab
                    .tabItem { Label("Capabilities", systemImage: "gearshape.2") }
                    .tag(3)

                ServerDiagnosticsTab(isVisible: selectedTab == 4)
                    .tabItem { Label("Status & Diagnostics", systemImage: "stethoscope") }
                    .tag(4)
            }
        }
        // Match the preview so the window/sheet has a sensible minimum size.
        .frame(minWidth: 600, minHeight: 500)
        .sheet(isPresented: $showCommunicationLog) {
            CommunicationLogView(viewModel: viewModel)
        }
    }

    // Header

    private var headerView: some View {
        HStack(spacing: 16) {
            // Connection status icon
            ZStack {
                Circle()
                    .fill(viewModel.isConnected ? Color.green.opacity(0.2) : Color.red.opacity(0.2))
                    .frame(width: 60, height: 60)

                Image(systemName: viewModel.isConnected ? "server.rack" : "bolt.slash")
                    .font(.title)
                    .foregroundStyle(viewModel.isConnected ? .green : .red)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(viewModel.isConnected ? ServerNaming.displayName(for: viewModel, in: pool) : String(localized: "Not Connected"))
                    .font(.title2)
                    .fontWeight(.semibold)

                if viewModel.isConnected {
                    Text(viewModel.serverUrl)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    HStack(spacing: 8) {
                        StatusBadge(text: String(localized: "Connected"), color: .green)

                        StatusBadge(text: securityModeName, color: .blue)
                    }
                }
            }

            Spacer()

            // The stack's log of this connection, also without the dialog.
            Button {
                showCommunicationLog = true
            } label: {
                Image(systemName: "text.alignleft")
            }
            .buttonStyle(.bordered)
            .help(Text("Communication Log…"))
            .accessibilityLabel(Text("Communication Log…"))

            if viewModel.isConnected {
                Button("Disconnect") {
                    // Same as the Connection menu (asks when work would be lost).
                    ConnectionActions.disconnect(viewModel, pool: pool, navigationState: navigationState)
                }
                .buttonStyle(.bordered)
            }

            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding()
        .background(.regularMaterial)
    }

    // Overview Tab

    private var overviewTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let info = viewModel.serverInfo {
                    // Application Info
                    InfoSection(title: "Application") {
                        InfoRow(label: "Name", value: info.applicationName)
                        InfoRow(label: "URI", value: info.applicationUri)
                        InfoRow(label: "Product URI", value: info.productUri)
                    }

                    // Connection Info
                    InfoSection(title: "Connection") {
                        InfoRow(label: "Endpoint URL", value: viewModel.serverUrl)

                        InfoRow(label: "Security Mode", value: securityModeName)
                        InfoRow(label: "Security Policy", value: securityPolicyName)
                        if let endpoint = currentEndpoint {
                            InfoRow(label: "Security Level", value: "\(endpoint.securityLevel)")
                        }
                    }

                    // Quick Stats
                    InfoSection(title: "Quick Stats") {
                        HStack(spacing: 24) {
                            StatBox(title: "Namespaces", value: "\(viewModel.namespaceArray.count)", icon: "list.number")
                            StatBox(title: "Endpoints", value: "\(info.endpoints.count)", icon: "link")
                            StatBox(title: "Subscriptions", value: "\(viewModel.subscriptions.count)", icon: "bell")
                        }
                    }
                } else {
                    notConnectedView
                }
            }
            .padding()
        }
    }

    // Endpoints Tab

    private var endpointsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let info = viewModel.serverInfo {
                    ForEach(info.endpoints) { endpoint in
                        // == compares URL, mode and policy (not the generated id).
                        EndpointCard(endpoint: endpoint, isSelected: currentEndpoint.map { $0 == endpoint } ?? false)
                    }
                } else {
                    notConnectedView
                }
            }
            .padding()
        }
    }

    // Namespaces Tab

    private var namespacesTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if !viewModel.namespaceArray.isEmpty {
                    ForEach(Array(viewModel.namespaceArray.enumerated()), id: \.offset) { index, uri in
                        HStack {
                            Text("ns=\(index)")
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 60, alignment: .leading)

                            Text(uri)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)

                            Spacer()

                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(uri, forType: .string)
                            } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .buttonStyle(.borderless)
                            .help(Text("Copy Namespace URI"))
                            .accessibilityLabel(Text("Copy Namespace URI"))
                        }
                        .padding(.vertical, 8)
                        .padding(.horizontal, 12)
                        .background(index % 2 == 0 ? Color.secondary.opacity(0.05) : Color.clear)
                        .clipShape(.rect(cornerRadius: 6))
                    }
                } else {
                    notConnectedView
                }
            }
            .padding()
        }
    }

    // Capabilities Tab

    private var capabilitiesTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if viewModel.isConnected {
                    // OPC UA Features
                    InfoSection(title: "OPC UA Features") {
                        CapabilityRow(name: "Events & Alarms", supported: viewModel.serverCapabilities.supportsEvents, icon: "bell.badge")
                        CapabilityRow(name: "Historical Data", supported: viewModel.serverCapabilities.supportsHistorizing, icon: "clock.arrow.circlepath")
                        CapabilityRow(name: "Audit Logging", supported: viewModel.serverCapabilities.supportsAudit, icon: "doc.text.magnifyingglass")
                        CapabilityRow(name: "Alarms & Conditions", supported: viewModel.serverCapabilities.supportsAlarms, icon: "exclamationmark.triangle")
                        CapabilityRow(name: "PubSub", supported: viewModel.serverCapabilities.supportsPubSub, icon: "antenna.radiowaves.left.and.right")
                        CapabilityRow(name: "Role-Based Security", supported: viewModel.serverCapabilities.supportsRoleBasedSecurity, icon: "person.badge.key")
                    }

                    // Operation Limits
                    InfoSection(title: "Operation Limits") {
                        let limits = viewModel.serverCapabilities.operationLimits
                        let reported = viewModel.serverCapabilities.operationLimitsReported
                        let text: (UInt32) -> String = { value in
                            guard reported else { return String(localized: "Not reported") }
                            return value > 0 ? "\(value)" : String(localized: "Unlimited")
                        }
                        InfoRow(label: "Max Nodes per Read", value: text(limits.maxNodesPerRead))
                        InfoRow(label: "Max Nodes per Write", value: text(limits.maxNodesPerWrite))
                        InfoRow(label: "Max Nodes per Browse", value: text(limits.maxNodesPerBrowse))
                        InfoRow(label: "Max Nodes per Method Call", value: text(limits.maxNodesPerMethodCall))
                        InfoRow(label: "Max Monitored Items", value: text(limits.maxMonitoredItemsPerCall))
                    }

                    // Server Profiles
                    if !viewModel.serverCapabilities.serverProfiles.isEmpty {
                        InfoSection(title: "Server Profiles") {
                            ForEach(viewModel.serverCapabilities.serverProfiles, id: \.self) { profile in
                                HStack {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                    Text(profile.components(separatedBy: "/").last ?? profile)
                                        .font(.subheadline)
                                }
                            }
                        }
                    }
                } else {
                    notConnectedView
                }
            }
            .padding()
        }
    }

    private var notConnectedView: some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.slash")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("Not connected to a server")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

// Status & Diagnostics

/// ServerStatus, BuildInfo, ServiceLevel and diagnostics summary of the
/// server (Part 5 standard nodes), parsed from one batch read.
struct ServerStatusSnapshot {
    enum ID {
        static let startTime: UInt32 = 2257
        static let currentTime: UInt32 = 2258
        static let state: UInt32 = 2259
        static let productName: UInt32 = 2261
        static let productUri: UInt32 = 2262
        static let manufacturerName: UInt32 = 2263
        static let softwareVersion: UInt32 = 2264
        static let buildNumber: UInt32 = 2265
        static let buildDate: UInt32 = 2266
        static let serviceLevel: UInt32 = 2267
        static let secondsTillShutdown: UInt32 = 2992
        static let shutdownReason: UInt32 = 2993
        static let redundancySupport: UInt32 = 3709
        static let diagnosticsEnabled: UInt32 = 2294
        static let currentSessionCount: UInt32 = 2277
        static let cumulatedSessionCount: UInt32 = 2278
        static let securityRejectedSessionCount: UInt32 = 2279
        static let rejectedSessionCount: UInt32 = 3705
        static let sessionTimeoutCount: UInt32 = 2281
        static let sessionAbortCount: UInt32 = 2282
        static let currentSubscriptionCount: UInt32 = 2285
        static let cumulatedSubscriptionCount: UInt32 = 2286
        static let rejectedRequestsCount: UInt32 = 2288

        static let all: [UInt32] = [startTime, currentTime, state, productName, productUri, manufacturerName,
                                    softwareVersion, buildNumber, buildDate, serviceLevel, secondsTillShutdown,
                                    shutdownReason, redundancySupport, diagnosticsEnabled, currentSessionCount,
                                    cumulatedSessionCount, securityRejectedSessionCount, rejectedSessionCount,
                                    sessionTimeoutCount, sessionAbortCount, currentSubscriptionCount,
                                    cumulatedSubscriptionCount, rejectedRequestsCount]
        static let diagnostics: [(id: UInt32, label: LocalizedStringKey)] = [
            (currentSessionCount, "Current sessions"),
            (cumulatedSessionCount, "Sessions since start"),
            (rejectedSessionCount, "Rejected sessions"),
            (securityRejectedSessionCount, "Rejected for security"),
            (sessionTimeoutCount, "Timed-out sessions"),
            (sessionAbortCount, "Aborted sessions"),
            (currentSubscriptionCount, "Current subscriptions"),
            (cumulatedSubscriptionCount, "Subscriptions since start"),
            (rejectedRequestsCount, "Rejected requests"),
        ]
    }

    /// Values by numeric ns=0 id; missing or Bad reads are absent.
    let values: [UInt32: VariantValue]

    func number(_ id: UInt32) -> Double? { values[id]?.numericValue }

    /// Whole number of a server value; nil for NaN, infinity or values beyond
    /// Int (Int(Double) would trap on what a non-conforming server sends).
    func int(_ id: UInt32) -> Int? {
        guard let value = number(id), value.isFinite else { return nil }
        return Int(exactly: value.rounded(.towardZero))
    }

    func text(_ id: UInt32) -> String? {
        switch values[id] {
        case .string(let text)?, .localizedText(let text)?:
            return text.isEmpty ? nil : text
        case nil, .null?:
            return nil
        case let value?:
            let text = value.description
            return text.isEmpty ? nil : text
        }
    }

    func date(_ id: UInt32) -> Date? {
        if case .dateTime(let date)? = values[id], date.timeIntervalSince1970 > 0 { return date }
        return nil
    }

    var state: Int? { int(ID.state) }

    /// ServerState (Part 5): 0 Running … 7 Unknown.
    var stateName: String? {
        guard let state else { return nil }
        switch state {
        case 0: return String(localized: "Running")
        case 1: return String(localized: "Failed")
        case 2: return String(localized: "No Configuration")
        case 3: return String(localized: "Suspended")
        case 4: return String(localized: "Shutdown")
        case 5: return String(localized: "Test")
        case 6: return String(localized: "Communication Fault")
        default: return String(localized: "Unknown")
        }
    }

    var secondsTillShutdown: Int? { int(ID.secondsTillShutdown) }

    /// The server announced it is going down (state Shutdown or a countdown).
    var isShuttingDown: Bool { state == 4 || (secondsTillShutdown ?? 0) > 0 }

    var serviceLevel: Int? { int(ID.serviceLevel) }

    /// Part 4 ranges: 0 maintenance, 1 no data, 2–199 degraded, 200–255 healthy.
    var serviceLevelColor: Color {
        guard let level = serviceLevel else { return .secondary }
        switch level {
        case 200...: return .green
        case 2..<200: return .orange
        default: return .red
        }
    }

    var diagnosticsEnabled: Bool? {
        if case .boolean(let on)? = values[ID.diagnosticsEnabled] { return on }
        return nil
    }

    /// RedundancySupport enumeration (None, Cold, Warm, Hot, Transparent, HotAndMirrored).
    var redundancyName: String? {
        guard let index = int(ID.redundancySupport) else { return nil }
        let names = ["None", "Cold", "Warm", "Hot", "Transparent", "HotAndMirrored"]
        return names.indices.contains(index) ? names[index] : String(index)
    }
}

/// Status & Diagnostics tab: refreshed every 5 s while it is shown.
private struct ServerDiagnosticsTab: View {
    let isVisible: Bool
    @Environment(MainViewModel.self) private var viewModel
    @State private var snapshot: ServerStatusSnapshot?
    @State private var readError: String?
    @State private var readAt: Date?
    @State private var isEnabling = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if !viewModel.isConnected {
                    notConnected
                } else if let snapshot {
                    if snapshot.isShuttingDown { shutdownBanner(snapshot) }
                    statusSection(snapshot)
                    buildSection(snapshot)
                    diagnosticsSection(snapshot)
                    clientSection
                } else if let readError {
                    Label(readError, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .padding()
        }
        .task(id: isVisible && viewModel.isConnected) {
            guard isVisible, viewModel.isConnected else { return }
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private var notConnected: some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.slash")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("Not connected to a server")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding()
    }

    private func shutdownBanner(_ snapshot: ServerStatusSnapshot) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = remainingSeconds(snapshot, now: context.date)
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("The server announced a shutdown")
                        .font(.headline)
                    if let remaining {
                        Text("in about \(remaining) s")
                    }
                    if let reason = snapshot.text(ServerStatusSnapshot.ID.shutdownReason) {
                        Text(verbatim: reason)
                            .foregroundStyle(.secondary)
                    }
                }
            } icon: {
                Image(systemName: "power")
            }
            .foregroundStyle(.orange)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .combine)
        }
    }

    /// Countdown from the last read (SecondsTillShutdown is a snapshot).
    private func remainingSeconds(_ snapshot: ServerStatusSnapshot, now: Date) -> Int? {
        guard let seconds = snapshot.secondsTillShutdown, seconds > 0 else { return nil }
        let elapsed = readAt.map { Int(now.timeIntervalSince($0)) } ?? 0
        return max(seconds - elapsed, 0)
    }

    private func statusSection(_ snapshot: ServerStatusSnapshot) -> some View {
        InfoSection(title: "Server Status") {
            InfoRow(label: "State", value: snapshot.stateName ?? String(localized: "Not reported"))
            HStack {
                Text("Service Level")
                    .foregroundStyle(.secondary)
                Spacer()
                Circle()
                    .fill(snapshot.serviceLevelColor)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(verbatim: snapshot.serviceLevel.map(String.init) ?? String(localized: "Not reported"))
            }
            .font(.subheadline)
            .accessibilityElement(children: .combine)
            if let start = snapshot.date(ServerStatusSnapshot.ID.startTime) {
                InfoRow(label: "Running Since", value: start.formatted(date: .abbreviated, time: .standard))
            }
            if let current = snapshot.date(ServerStatusSnapshot.ID.currentTime), let readAt {
                // Clock offset matters for certificates and timestamps.
                let offset = current.timeIntervalSince(readAt)
                InfoRow(label: "Server Time",
                        value: "\(current.formatted(date: .omitted, time: .standard)) (\(String(format: "%+.1f", offset)) s)")
            }
            if let redundancy = snapshot.redundancyName {
                InfoRow(label: "Redundancy", value: redundancy)
            }
            if let readAt {
                Text("Updated \(readAt.formatted(date: .omitted, time: .standard)), every 5 s while shown")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func buildSection(_ snapshot: ServerStatusSnapshot) -> some View {
        InfoSection(title: "Build Info") {
            let id = ServerStatusSnapshot.ID.self
            InfoRow(label: "Product", value: snapshot.text(id.productName) ?? "–")
            InfoRow(label: "Manufacturer", value: snapshot.text(id.manufacturerName) ?? "–")
            InfoRow(label: "Software Version", value: snapshot.text(id.softwareVersion) ?? "–")
            InfoRow(label: "Build Number", value: snapshot.text(id.buildNumber) ?? "–")
            InfoRow(label: "Build Date",
                    value: snapshot.date(id.buildDate)?.formatted(date: .abbreviated, time: .omitted) ?? "–")
            InfoRow(label: "Product URI", value: snapshot.text(id.productUri) ?? "–")
        }
    }

    private func diagnosticsSection(_ snapshot: ServerStatusSnapshot) -> some View {
        InfoSection(title: "Server Diagnostics") {
            switch snapshot.diagnosticsEnabled {
            case true?:
                ForEach(Array(ServerStatusSnapshot.ID.diagnostics.enumerated()), id: \.offset) { _, entry in
                    InfoRow(label: entry.label,
                            value: snapshot.int(entry.id).map(String.init) ?? "–")
                }
            case false?:
                HStack {
                    Text("Diagnostics are switched off on the server.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    // A write like any other: off on a read-only connection.
                    Button("Enable") { enableDiagnostics() }
                        .disabled(isEnabling || viewModel.isReadOnly)
                        .help(viewModel.isReadOnly
                              ? Text(verbatim: BrowserNodeActions.readOnlyNote)
                              : Text("Writes EnabledFlag = true (needs write access on the server)"))
                }
                .font(.subheadline)
            case nil:
                Text("The server does not provide a diagnostics summary.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var clientSection: some View {
        InfoSection(title: "This Client") {
            InfoRow(label: "Subscriptions", value: "\(viewModel.subscriptionCount)")
            InfoRow(label: "Monitored Items", value: "\(viewModel.monitoredItemCount)")
            if viewModel.pendingRestoreCount > 0 {
                InfoRow(label: "Waiting to Be Restored", value: "\(viewModel.pendingRestoreCount)")
            }
            InfoRow(label: "Recording",
                    value: viewModel.persistToDatabase ? String(localized: "On") : String(localized: "Off"))
        }
    }

    private func refresh() async {
        let ids = ServerStatusSnapshot.ID.all
        do {
            let results = try await viewModel.opcuaService.readValues(of: ids.map { OPCUANodeId(numericId: $0) })
            guard !Task.isCancelled else { return }
            var values: [UInt32: VariantValue] = [:]
            for (id, result) in zip(ids, results) where result.isGood {
                values[id] = result.value.typedValue
            }
            snapshot = ServerStatusSnapshot(values: values)
            readAt = Date()
            readError = nil
        } catch {
            readError = error.localizedDescription
        }
    }

    private func enableDiagnostics() {
        isEnabling = true
        Task {
            defer { isEnabling = false }
            do {
                try await viewModel.opcuaService.writeValue(OPCUAVariant(typedValue: .boolean(true), type: .boolean),
                                                            to: OPCUANodeId(numericId: ServerStatusSnapshot.ID.diagnosticsEnabled))
                await refresh()
            } catch {
                ToastManager.shared.error(String(localized: "Diagnostics could not be enabled"),
                                          message: error.localizedDescription)
            }
        }
    }
}

// Supporting Views

struct StatusBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .clipShape(.rect(cornerRadius: 4))
    }
}

struct InfoSection<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: Content

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.headline)
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct InfoRow: View {
    let label: LocalizedStringKey
    let value: String

    var body: some View {
        HStack {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .textSelection(.enabled)
        }
        .font(.subheadline)
    }
}

struct StatBox: View {
    let title: LocalizedStringKey
    let value: String
    let icon: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(.blue)

            Text(value)
                .font(.title)
                .fontWeight(.bold)

            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding()
        .background(Color.secondary.opacity(0.05))
        .clipShape(.rect(cornerRadius: 8))
    }
}

struct EndpointCard: View {
    let endpoint: OPCUAEndpoint
    let isSelected: Bool

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: endpoint.securityMode.iconName)
                        .foregroundStyle(securityColor)
                        .accessibilityHidden(true)

                    Text(endpoint.endpointUrl)
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .lineLimit(1)
                }

                HStack(spacing: 12) {
                    Label(endpoint.securityMode.displayName, systemImage: "lock")
                    Label(endpoint.securityPolicyName, systemImage: "shield")
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    if endpoint.supportsAnonymous {
                        TokenBadge(text: "Anonymous", icon: "person.fill.questionmark")
                    }
                    if endpoint.supportsUserPassword {
                        TokenBadge(text: "Password", icon: "key")
                    }
                    if endpoint.supportsCertificate {
                        TokenBadge(text: "Certificate", icon: "signature")
                    }
                }
            }

            Spacer()

            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityLabel(Text("Current Endpoint"))
            }
        }
        .padding()
        .background(isSelected ? Color.accentColor.opacity(0.1) : Color.secondary.opacity(0.05))
        .clipShape(.rect(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
        )
    }

    private var securityColor: Color {
        switch endpoint.securityMode {
        case .signAndEncrypt: return .securitySignEncrypt
        case .sign: return .securitySign
        case .none: return .securityNone
        case .invalid: return .statusError
        }
    }
}

struct TokenBadge: View {
    let text: LocalizedStringKey
    let icon: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
            Text(text)
                .font(.caption2)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.blue.opacity(0.1))
        .clipShape(.rect(cornerRadius: 4))
    }
}

struct CapabilityRow: View {
    let name: LocalizedStringKey
    let supported: Bool
    let icon: String

    var body: some View {
        HStack {
            Image(systemName: icon)
                .frame(width: 24)
                .foregroundStyle(supported ? .blue : .secondary)

            Text(name)

            Spacer()

            // Absence is shown as "not reported": servers rarely list every facet.
            Image(systemName: supported ? "checkmark.circle.fill" : "minus.circle")
                .foregroundStyle(supported ? .green : .secondary)
                .help(supported ? Text("Supported") : Text("Not reported by the server"))
                .accessibilityLabel(supported ? Text("Supported") : Text("Not reported by the server"))
        }
        .padding(.vertical, 4)
    }
}

#Preview {
    ServerInfoView()
        .environment(MainViewModel())
        .environment(NavigationState())
        .environment(ConnectionPool())
        .frame(minWidth: 600, minHeight: 500)
}
