//
//  ImprovedStatusBarView.swift
//  OPC_player
//
//  Improved status bar with better information display and quick actions
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct ImprovedStatusBarView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(NavigationState.self) private var navigationState
    @Environment(ConnectionPool.self) private var pool
    @State private var isExpanded = false
    @State private var showServers = false
    @State private var showHistory = false
    private var toasts: ToastManager { .shared }
    /// Server BuildInfo.SoftwareVersion, read once per connection.
    @State private var serverSoftwareVersion: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Server_ServerStatus_BuildInfo_SoftwareVersion (UA Part 5).
    private static let softwareVersionNodeId = OPCUANodeId(numericId: 2264)

    var body: some View {
        VStack(spacing: 0) {
            // Subtle top border
            Rectangle()
                .fill(Color.primary.opacity(0.06))
                .frame(height: 0.5)

            // Main status bar
            HStack(spacing: 0) {
                // Connection status (clickable). Gets its width first, so
                // the attempt number of a reconnect stays readable.
                connectionStatusButton
                    .layoutPriority(2)

                statusDivider

                // Server info: before the safety notice when space is short
                serverInfoSection
                    .layoutPriority(1)

                statusDivider

                // Current node
                nodeInfoSection

                Spacer()

                // Intended use, always visible (not for safety-critical control)
                SafetyStatusIndicator()

                statusDivider

                // Other connections (a failed one in the background stays visible)
                if pool.hasSeveralConnections {
                    serversSection
                    statusDivider
                }

                // Read-only mode of this connection (live plants)
                if viewModel.isReadOnly {
                    readOnlyIndicator
                        .layoutPriority(1)
                    statusDivider
                }

                // Recording and sleep prevention of this connection
                RecordingIndicator(viewModel: viewModel, pool: pool)

                statusDivider

                // Activity (nothing to show while disconnected)
                if viewModel.isLoading || viewModel.isConnected {
                    activitySection

                    statusDivider
                }

                // Subscriptions
                subscriptionsSection

                statusDivider

                // App messages, also the ones that already disappeared
                notificationHistoryButton

                statusDivider

                // Time
                timeSection

                statusDivider

                detailsToggle
            }
            .font(.system(size: 11))
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.xs + 1)
            .frame(height: 28)
            .liquidGlassBackground(.toolbar, in: Rectangle())

            // Expandable details
            if isExpanded {
                expandedDetailsView
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        // Refresh the version badge whenever the connection changes.
        .task(id: viewModel.connectionState) {
            await loadServerSoftwareVersion()
        }
    }

    // Details toggle (explicit button instead of a tap on the whole bar)

    private var detailsToggle: some View {
        Button {
            withAnimation(reduceMotion ? nil : DesignTokens.Animation.spring) {
                isExpanded.toggle()
            }
        } label: {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isExpanded ? Text("Hide Details") : Text("Show Details"))
        .accessibilityLabel(isExpanded ? Text("Hide Details") : Text("Show Details"))
    }

    private func loadServerSoftwareVersion() async {
        guard viewModel.isConnected else {
            serverSoftwareVersion = nil
            return
        }
        do {
            let value = try await viewModel.opcuaService.readValue(of: Self.softwareVersionNodeId)
            guard !Task.isCancelled else { return }
            let text = value.value.description.trimmingCharacters(in: .whitespacesAndNewlines)
            serverSoftwareVersion = (value.isGood && !text.isEmpty) ? text : nil
        } catch {
            // Optional server attribute: no badge rather than an error.
            serverSoftwareVersion = nil
        }
    }

    // Status Divider

    private var statusDivider: some View {
        Divider()
            .frame(height: 14)
            .padding(.horizontal, DesignTokens.Spacing.sm)
    }

    // Connection Status

    /// Traffic light plus state text; no pop-up on click (⌘K and the toolbar
    /// open the connection dialog), a context menu offers the actions.
    private var connectionStatusButton: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            ConnectionLight(phase: ConnectionLight.phase(of: viewModel), size: 8)
            if viewModel.isReconnecting {
                Text(verbatim: ReconnectText.attempt(viewModel.reconnectAttempts))
                    .foregroundStyle(Color.statusConnecting)
            } else if reconnectStopped {
                Text(verbatim: ReconnectText.stopped)
                    .foregroundStyle(Color.statusError)
            } else {
                Text(viewModel.connectionState.displayName)
                    .foregroundStyle(connectionStatusColor)
            }
        }
        .lineLimit(1)
        // Keeps the start and the attempt number when space is short.
        .truncationMode(.middle)
        .accessibilityElement(children: .combine)
        .help(Text(verbatim: connectionHelp))
        .contextMenu {
            Button(viewModel.isConnected ? "Connection Settings" : "Connect to Server") {
                navigationState.presentSheet(.connection)
            }
            // A secure reconnect stopped on the certificate opens the
            // connection dialog instead of retrying with the old trust.
            if viewModel.isReconnecting || reconnectStopped {
                Button(String(localized: "Retry Now")) {
                    ConnectionActions.reconnect(viewModel, pool: pool, navigationState: navigationState)
                }
            } else if viewModel.isConnected || viewModel.resumesReverseConnect {
                // A reverse connection whose reconnect failed listens again.
                Button(String(localized: "connection.reconnect")) {
                    ConnectionActions.reconnect(viewModel, pool: pool, navigationState: navigationState)
                }
            }
            if viewModel.isConnected || viewModel.isReconnecting || reconnectStopped
                || viewModel.resumesReverseConnect {
                Button(String(localized: "connection.disconnect")) {
                    ConnectionActions.disconnect(viewModel, pool: pool, navigationState: navigationState)
                }
            }
        }
    }

    /// The automatic reconnect gave up; the client waits for Retry Now.
    private var reconnectStopped: Bool { AttentionRules.reconnectStopped(viewModel) }

    // Read-only

    /// Lock with "Read-only"; a click (or the context menu) turns the mode
    /// off again after asking, the same switch as Connection ▸ Read-Only Mode.
    private var readOnlyIndicator: some View {
        Button {
            ReadOnlyMode.toggle(viewModel, pool: pool)
        } label: {
            // The lock alone when the bar is too narrow for the label.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 3) {
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                    Text("Read-only")
                        .lineLimit(1)
                        .fixedSize()
                }
                Image(systemName: "lock.fill")
                    .font(.caption2)
            }
            .foregroundStyle(Color.orange)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text("Read-only connection: writing, method calls, alarm acknowledgement, node management and history updates are turned off. Click to allow them again."))
        .accessibilityLabel(Text("Read-only connection"))
        .accessibilityHint(Text("Turns read-only mode off for this connection"))
    }

    /// Attempt, last error, next try and since when the connection is down.
    private var connectionHelp: String {
        guard viewModel.isReconnecting || reconnectStopped else { return String(localized: "Connection status") }
        var lines = [viewModel.isReconnecting ? ReconnectText.attempt(viewModel.reconnectAttempts) : ReconnectText.stopped]
        if let error = viewModel.lastReconnectError, !error.isEmpty {
            lines.append(String(localized: "Last error: \(error)"))
        }
        if let next = viewModel.nextReconnectAt {
            lines.append(String(localized: "Next try at \(next.formatted(date: .omitted, time: .standard))"))
        }
        if let since = viewModel.disconnectedSince {
            lines.append(String(localized: "Down since \(since.formatted(date: .omitted, time: .standard))"))
        }
        return lines.joined(separator: "\n")
    }

    // Other connections

    private var serversSection: some View {
        let total = pool.connections.count
        let connected = pool.connectedCount
        let disrupted = pool.connections.count {
            AttentionRules.phase(of: $0.viewModel).isDisrupted
        }
        return Button {
            showServers.toggle()
        } label: {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: disrupted > 0 ? "exclamationmark.triangle.fill" : "server.rack")
                    .font(.caption2)
                    .foregroundStyle(disrupted > 0 ? Color.statusError : .secondary)
                Text("\(connected)/\(total) servers")
                    .foregroundStyle(disrupted > 0 ? Color.statusError : .secondary)
                    .monospacedDigit()
            }
        }
        .buttonStyle(.plain)
        .help(Text("\(connected) of \(total) server connections are connected"))
        .accessibilityLabel(Text("\(connected) of \(total) server connections are connected"))
        .accessibilityValue(disrupted > 0 ? Text("\(disrupted) with problems") : Text(verbatim: ""))
        .popover(isPresented: $showServers, arrowEdge: .top) {
            ServerConnectionsPopover { id in
                pool.activate(id, navigationState: navigationState)
                showServers = false
            }
            .environment(pool)
        }
    }

    // Notification history

    private var notificationHistoryButton: some View {
        Button {
            showHistory.toggle()
        } label: {
            ZStack(alignment: .topTrailing) {
                // "bell" stands for subscriptions next to it.
                Image(systemName: "tray.full")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if toasts.unreadCount > 0 {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 6, height: 6)
                        .offset(x: 3, y: -2)
                }
            }
            .frame(width: 18, height: 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text("Notification History"))
        .accessibilityLabel(Text("Notification History"))
        .accessibilityValue(toasts.unreadCount > 0 ? Text("\(toasts.unreadCount) new") : Text(verbatim: ""))
        .popover(isPresented: $showHistory, arrowEdge: .top) {
            ToastHistoryView()
        }
    }

    private var connectionStatusColor: Color {
        switch viewModel.connectionState {
        case .connected: return .statusConnected
        case .connecting: return .statusConnecting
        case .disconnected: return .secondary
        case .error(_): return .statusError
        }
    }

    // Server Info

    private var serverInfoSection: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            if viewModel.isConnected || viewModel.isReconnecting || reconnectStopped {
                Image(systemName: "server.rack")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                // The version badge goes first when the name would be cut.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        CappedWidthLayout(maxWidth: 220) {
                            serverNameText
                        }
                        if let version = serverSoftwareVersion {
                            Badge(verbatim: "v\(version)", color: .secondary, style: .subtle)
                                .help(Text("Server software version"))
                                .accessibilityLabel(Text("Server software version \(version)"))
                        }
                    }
                    CappedWidthLayout(minWidth: 90, maxWidth: 220) {
                        serverNameText
                    }
                }
            } else {
                Text("No server")
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var serverNameText: some View {
        Text(serverDisplayName)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(Text(verbatim: viewModel.serverUrl))
    }

    /// Alias or server name, with host:port when another connection has the same name.
    private var serverDisplayName: String {
        ServerNaming.displayName(for: viewModel, in: pool)
    }

    // Node Info

    private var nodeInfoSection: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            if let node = viewModel.selectedNode {
                Image(systemName: node.nodeClass.iconName)
                    .font(.caption2)
                    .foregroundStyle(node.nodeClass.iconColor)

                // As wide as the name (at most 220 pt), so the copy button
                // sits right after it; truncates in the middle only when the
                // bar is genuinely tight.
                CappedWidthLayout(maxWidth: 220) {
                    Text(node.displayName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(node.nodeId.toString(), forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Copy NodeId")
                .accessibilityLabel(Text("Copy NodeId"))
            } else if viewModel.isConnected {
                Image(systemName: "folder")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Text("\(viewModel.rootNodes.count) root nodes")
                    .foregroundStyle(.secondary)
            } else {
                Text("No selection")
                    .foregroundStyle(.tertiary)
            }
        }
    }

    // Activity

    private var activitySection: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            if viewModel.isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 12, height: 12)

                Text("Loading…")
                    .foregroundStyle(.secondary)
            } else if viewModel.isConnected {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(Color.statusConnected)

                Text("Ready")
                    .foregroundStyle(.secondary)
            }
        }
    }

    // Subscriptions

    private var subscriptionsSection: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Image(systemName: "bell")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Text("\(viewModel.subscriptionCount)")
                .foregroundStyle(viewModel.subscriptionCount == 0 ? .secondary : .primary)

            if viewModel.monitoredItemCount > 0 {
                Text("(\(viewModel.monitoredItemCount))")
                    .foregroundStyle(.secondary)
            }
        }
        .help("\(viewModel.subscriptionCount) subscriptions, \(viewModel.monitoredItemCount) monitored items")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(viewModel.subscriptionCount) subscriptions, \(viewModel.monitoredItemCount) monitored items"))
    }

    // Time

    // TimelineView keeps the per-minute refresh local to the clock instead
    // of re-rendering the whole status bar.
    private var timeSection: some View {
        TimelineView(.everyMinute) { context in
            Text(context.date, style: .time)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 60, alignment: .trailing)
        }
    }

    // Expanded Details

    private var expandedDetailsView: some View {
        HStack(spacing: DesignTokens.Spacing.xl) {
            // Namespaces
            if viewModel.isConnected {
                StatusDetailCard(
                    icon: "list.number",
                    label: "Namespaces",
                    value: "\(viewModel.namespaceArray.count)"
                )
            }

            // Endpoints
            if let info = viewModel.serverInfo {
                StatusDetailCard(
                    icon: "link",
                    label: "Endpoints",
                    value: "\(info.endpoints.count)"
                )
            }

            // Security of the live session (also without a discovered endpoint)
            if viewModel.isConnected {
                StatusDetailCard(
                    icon: "lock.shield",
                    label: "Security",
                    value: (viewModel.selectedEndpoint?.securityMode ?? viewModel.configuration.securityMode).displayName
                )
            }

            // Data changes
            if !viewModel.dataChanges.isEmpty {
                StatusDetailCard(
                    icon: "arrow.triangle.2.circlepath",
                    label: "Data Changes",
                    value: "\(viewModel.dataChanges.count)"
                )
            }

            // Events
            if !viewModel.events.isEmpty {
                StatusDetailCard(
                    icon: "exclamationmark.triangle",
                    label: "Events",
                    value: "\(viewModel.events.count)"
                )
            }

            Spacer()
        }
        .font(.caption2)
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.sm)
        .liquidGlassBackground(.elevated, in: Rectangle())
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 1)
        }
    }
}

// Status Detail Card

struct StatusDetailCard: View {
    let icon: String
    let label: LocalizedStringKey
    let value: String

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Image(systemName: icon)
                .foregroundStyle(.blue)
                .accessibilityHidden(true)

            // Localized label with a verbatim ":" (Text + Text is deprecated).
            HStack(spacing: 0) {
                Text(label)
                Text(verbatim: ":")
            }
            .foregroundStyle(.secondary)

            Text(value)
                .fontWeight(.medium)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(verbatim: value))
    }
}

// Recording

/// REC dot of the shown connection (click switches recording) and the
/// "kept awake" mark while any connection records with sleep prevention.
/// Reads the view models' observable recording mirrors, so other
/// connections switching recording update it too.
private struct RecordingIndicator: View {
    let viewModel: MainViewModel
    let pool: ConnectionPool
    @AppStorage("preventSleepWhileRecording") private var preventSleep = true

    var body: some View {
        let recording = viewModel.persistToDatabase
        let isConnected = viewModel.isConnected
        let keepsAwake = preventSleep && pool.connections.contains {
            $0.viewModel.persistToDatabase && Self.hasSession($0.viewModel)
        }
        HStack(spacing: DesignTokens.Spacing.sm) {
            Button {
                viewModel.persistToDatabase.toggle()
            } label: {
                HStack(spacing: 3) {
                    Circle()
                        .fill(recording && isConnected ? Color.red : Color.secondary.opacity(0.4))
                        .frame(width: 7, height: 7)
                    Text(verbatim: "REC")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(recording && isConnected ? Color.red : .secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(recording
                  ? Text("Recording to the local history is on. Click to stop recording this connection.")
                  : Text("Recording to the local history is off. Click to record this connection."))
            .accessibilityLabel(Text("Record to History"))
            .accessibilityValue(recording ? Text("On") : Text("Off"))

            if keepsAwake {
                Image(systemName: "powersleep")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .help(Text("The Mac is kept awake while recording (Settings ▸ History)"))
                    .accessibilityLabel(Text("Sleep prevented while recording"))
            }
        }
    }

    /// The client exists while connected, reconnecting or after a stopped
    /// reconnect (observable states instead of the untracked `hasClient`).
    private static func hasSession(_ viewModel: MainViewModel) -> Bool {
        viewModel.isConnected || viewModel.isReconnecting || viewModel.isReconnectStopped
    }
}

/// All server connections with state, since when they are down and the
/// last error; a click shows the connection.
private struct ServerConnectionsPopover: View {
    @Environment(ConnectionPool.self) private var pool
    let activate: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            Text("Server Connections")
                .font(.headline)
            ForEach(pool.connections) { connection in
                let viewModel = connection.viewModel
                Button {
                    activate(connection.id)
                } label: {
                    HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                        ConnectionLight(phase: ConnectionLight.phase(of: viewModel), size: 9)
                            .padding(.top, 3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: ServerNaming.displayName(for: viewModel, in: pool))
                                .font(.callout.weight(connection.id == pool.activeID ? .semibold : .regular))
                            Text(verbatim: "\(MainViewModel.hostLabel(for: viewModel.serverUrl)) · \(stateText(viewModel))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let since = viewModel.disconnectedSince, !viewModel.isConnected {
                                Text("Down since \(since.formatted(date: .omitted, time: .standard))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let error = viewModel.lastReconnectError, !viewModel.isConnected {
                                Text(verbatim: error)
                                    .font(.caption)
                                    .foregroundStyle(Color.statusError)
                                    .lineLimit(3)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                        if viewModel.isReadOnly {
                            Image(systemName: "lock.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .help(Text("Read-only connection"))
                                .accessibilityLabel(Text("Read-only connection"))
                        }
                        let alarms = viewModel.unacknowledgedAlarmCount
                        if alarms > 0 {
                            Text(verbatim: "\(alarms)")
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .background(Capsule().fill(.red))
                                .help(Text("\(alarms) unacknowledged alarms"))
                                .accessibilityLabel(Text("\(alarms) unacknowledged alarms"))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text("Shows this server in the window"))
            }
        }
        .padding()
        .frame(width: 340)
    }

    private func stateText(_ viewModel: MainViewModel) -> String {
        if viewModel.isReconnecting { return ReconnectText.attempt(viewModel.reconnectAttempts) }
        return AttentionRules.reconnectStopped(viewModel) ? ReconnectText.stopped : viewModel.connectionState.displayName
    }
}

#Preview {
    VStack {
        Spacer()
        ImprovedStatusBarView()
    }
    .frame(width: 900, height: 150)
    .environment(MainViewModel())
    .environment(NavigationState())
    .environment(ConnectionPool())
}
