//
//  ContentView.swift
//  OPC_player
//
//  Main content view with sidebar navigation
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct MainContentView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(NavigationState.self) private var navigationState
    @Environment(ConnectionPool.self) private var pool
    @Environment(\.openWindow) private var openWindow
    @AppStorage(MonitorPanelPosition.storageKey) private var panelPosition: MonitorPanelPosition = .trailing
    /// Connection profiles (Recent Servers), for "Connect to <last server>".
    @AppStorage(NavigationState.recentServersKey) private var recentServersData = Data()
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// The detail column is too narrow for the Data Monitor docked at the side.
    @State private var detailTooNarrowForSidePanel = false

    /// Where the panel is shown: above the content when the chosen side
    /// position does not fit (minimum window size with the node tree). A
    /// hidden panel keeps the chosen position, so resizing the window never
    /// rebuilds the content while no panel is shown.
    private var effectivePanelPosition: MonitorPanelPosition {
        MonitorPanelPosition.effective(panelPosition, panelShown: showsMonitorPanel,
                                       tooNarrow: detailTooNarrowForSidePanel)
    }

    /// A session exists or is being restored: the live views stay (with a
    /// banner while reconnecting or after the reconnect stopped) instead of
    /// the onboarding screen.
    private var hasSession: Bool { viewModel.isConnected || isInterrupted }

    /// Reconnecting, or the automatic reconnect stopped with the client and
    /// its subscriptions kept (waits for Retry Now or Disconnect).
    private var isInterrupted: Bool { viewModel.isReconnecting || AttentionRules.reconnectStopped(viewModel) }

    /// After a drop without a running reconnect (e.g. the server shut down and
    /// the session could not be restored yet) the Data Monitor keeps its last
    /// values, marked stale by the monitor itself, instead of the onboarding
    /// screen. Only read while there is no session, so live data refreshes
    /// never invalidate this view.
    private var keepsStaleMonitor: Bool {
        let store = viewModel.monitorStore
        return Self.keepsStaleMonitor(isRestoring: store.isRestoring, hasEverConnected: viewModel.hasEverConnected,
                                      hasItems: !store.currentItems.isEmpty)
    }

    /// The rule of `keepsStaleMonitor` (unit tested).
    static func keepsStaleMonitor(isRestoring: Bool, hasEverConnected: Bool, hasItems: Bool) -> Bool {
        isRestoring || (hasEverConnected && hasItems)
    }

    /// The side panel would duplicate the Data Monitor tab: hidden while that
    /// tab is in front (the user's panel choice is kept for the other tabs).
    private var showsMonitorPanel: Bool {
        navigationState.showMonitorPanel && navigationState.selectedTab != .monitor
    }

    /// Newest connection profile, offered on the empty screen.
    private var lastProfile: ConnectionProfile? {
        ConnectionProfileStore.decode(recentServersData).first
    }

    /// Unsaved NodeSet work, shown as the dot in the close button.
    private var hasUnsavedNodeSets: Bool {
        viewModel.nodeSetEditorVM.hasUnsavedChanges || viewModel.classicNodeSetVM.hasUnsavedChanges
    }

    var body: some View {
        @Bindable var viewModel = viewModel
        @Bindable var navigationState = navigationState
        return VStack(spacing: 0) {
            // Address bar (while a session exists and browsing)
            if navigationState.selectedTab == .browser && hasSession {
                AddressBarView()
                    .id(pool.activeID)
                    // Its suggestion dropdown hangs below the bar, over the split view.
                    .zIndex(1)
            }

            if isInterrupted {
                ReconnectBanner()
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            // Server announced a shutdown (kept during the reconnect after it).
            ServerShutdownBanner(viewModel: viewModel,
                                 serverName: ServerNaming.displayName(for: viewModel, in: pool))
                .id(pool.activeID)

            NavigationSplitView(columnVisibility: $columnVisibility) {
                sidebarContent
            } content: {
                // Node tree (only when browsing a server with a session). For
                // every other tab there is no middle column, so collapse it to
                // 0 width instead of leaving an empty grey column.
                if navigationState.selectedTab == .browser && hasSession {
                    // Fresh view state per server connection (ids of one
                    // server mean nothing on another).
                    ImprovedNodeBrowserView()
                        .id(pool.activeID)
                        // Sidebar, tree and detail fit the 980 pt minimum window.
                        .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 480)
                } else {
                    // Color.clear (a real, zero-sizable view) collapses the column;
                    // EmptyView leaves a default-width empty grey column behind.
                    Color.clear
                        .navigationSplitViewColumnWidth(0)
                }
            } detail: {
                // Main content. A behind-window vibrancy layer replaces the
                // opaque NavigationSplitView detail background so Liquid Glass
                // surfaces read with Tahoe depth (desktop shows through).
                // Data Monitor side panel next to the content. An AppKit split
                // view, not .inspector: the inspector's toolbar handling ran
                // into an endless layout loop with this window's toolbar.
                // The branch depends on the position, so showing/hiding the panel
                // keeps mainContent's identity (search, selection, drafts). Only a
                // shown side panel in a too narrow column moves to the top, which
                // swaps the split view once (with a margin against flicker).
                Group {
                    if effectivePanelPosition == .top {
                        VSplitView {
                            if showsMonitorPanel {
                                monitorPanel
                                    .id(pool.activeID)
                                    .frame(minHeight: 170, idealHeight: 280, maxHeight: .infinity)
                            }
                            mainContent
                                .id(pool.activeID)
                                .frame(minHeight: 260, maxHeight: .infinity)
                        }
                    } else {
                        HSplitView {
                            // Small minimums so the panel fits the window's minimum size.
                            mainContent
                                .id(pool.activeID)
                                .frame(minWidth: MonitorPanelPosition.contentMinWidth, maxWidth: .infinity,
                                       maxHeight: .infinity)
                            if showsMonitorPanel {
                                monitorPanel
                                    .id(pool.activeID)
                                    .frame(minWidth: MonitorPanelPosition.panelMinWidth, idealWidth: 400,
                                           maxWidth: 900, maxHeight: .infinity)
                            }
                        }
                    }
                }
                // The content keeps its minimum width, so the node detail is not
                // cut off on both sides when the tree column is dragged wide.
                // The side panel limit lies above it, so the measurement still
                // sees when the panel no longer fits.
                .frame(minWidth: MonitorPanelPosition.contentMinWidth, maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    let narrow = MonitorPanelPosition.isTooNarrowForSidePanel(
                        detailWidth: width, wasTooNarrow: detailTooNarrowForSidePanel)
                    if narrow != detailTooNarrowForSidePanel { detailTooNarrowForSidePanel = narrow }
                }
                // Values shown while reconnecting are the last ones received.
                .opacity(isInterrupted && navigationState.selectedTab.requiresConnection ? 0.7 : 1)
                .background(VisualEffectBackground().ignoresSafeArea())
                // Workspace restore offers, last session, dialog queue: over
                // the detail column only, so the sidebar and the status bar
                // stay usable while they are shown.
                .workspaceBanners(pool: pool, navigationState: navigationState)
            }
            .navigationTitle(navigationState.selectedTab.localizedTitle)
            // Which server the window shows, once there are several.
            .navigationSubtitle(pool.hasSeveralConnections ? ServerNaming.displayName(for: viewModel, in: pool) : "")
            .toolbar {
                toolbarContent
            }

            // Status bar at bottom (View > Hide Status Bar)
            if navigationState.showStatusBar {
                ImprovedStatusBarView()
                    .id(pool.activeID)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isInterrupted)
        // View ▸ Hide Sidebar: in the three-column split "hidden" is
        // .doubleColumn (node tree and detail stay); the state is kept
        // across launches by NavigationState.
        .onChange(of: navigationState.showSidebar, initial: true) { _, visible in
            let wanted: NavigationSplitViewVisibility = visible ? .all : .doubleColumn
            if columnVisibility != wanted { columnVisibility = wanted }
        }
        .onChange(of: columnVisibility) { _, newValue in
            let visible = newValue == .all || newValue == .automatic
            if navigationState.showSidebar != visible { navigationState.showSidebar = visible }
        }
        .sheet(isPresented: $navigationState.showConnectionSheet,
               onDismiss: { pool.discardIfUnused(navigationState: navigationState) }) {
            ImprovedConnectionView()
        }
        .sheet(isPresented: $navigationState.showGlobalSearch) {
            GlobalSearchView()
        }
        .sheet(isPresented: $navigationState.showServerInfo) {
            ServerInfoView()
        }
        .sheet(isPresented: $navigationState.showDiscoverServers,
               onDismiss: { pool.discardIfUnused(navigationState: navigationState) }) {
            // Discover-Servers reuses the connection sheet and starts endpoint
            // discovery right away.
            ImprovedConnectionView(autoDiscover: true)
        }
        .sheet(isPresented: $navigationState.showCertificateTrust) {
            // Client certificate (view, export, renew, import) and trusted servers.
            CertificateManagementView()
        }
        .sheet(isPresented: $navigationState.showQuery) {
            QueryView()
                .environment(viewModel)
        }
        // About has one place: its own window (Application menu, toolbar).
        // The old sheet flag still works and is forwarded there.
        .onChange(of: navigationState.showAboutSheet) { _, requested in
            guard requested else { return }
            navigationState.showAboutSheet = false
            openWindow(id: WindowID.about)
        }
        // Sparkline histories collect from launch, not only while the
        // Data Monitor tab is visible.
        .background(MainWindowTracker().frame(width: 0, height: 0))
        .onAppear { MainWindow.registerOpener(openWindow) }
        .focusedSceneValue(\.isMainScene, true)
        .windowDocumentEdited(hasUnsavedNodeSets)
        .onChange(of: viewModel.connectionState) { _, newState in
            // Every disconnect path (menu, status bar, sidebar): a new session publishes.
            // A transient drop keeps the pause: the restored subscriptions keep their mode.
            // (File ▸ Open Recent is fed by AppNotifier on real connects only.)
            if newState == .disconnected && !isInterrupted { navigationState.publishingPaused = false }
        }
        // Toast notifications overlay
        .withToasts(primary: true)
        // Global modal progress overlay for long-running operations
        // (export, C++ generation, iCloud save). Driven by viewModel.busyMessage.
        .overlay {
            if let message = viewModel.busyMessage {
                ZStack {
                    // Liquid-Glass scrim instead of a flat black wash, so the
                    // busy overlay reads with Tahoe depth over the content.
                    Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
                    VStack(spacing: 14) {
                        ProgressView()
                            .controlSize(.large)
                            .accessibilityHidden(true)
                        Text(message)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        // busyMessage is only set by the NodeSet exports
                        // (iCloud save, C++ export); nothing is written
                        // when they are cancelled.
                        Button(String(localized: "Cancel")) {
                            viewModel.cancelNodeSetExport()
                        }
                        .keyboardShortcut(.cancelAction)
                        .help(Text("Stop the export; no file is written"))
                        .accessibilityLabel(Text("Cancel export"))
                    }
                    .padding(28)
                    .frame(maxWidth: 420)
                    .liquidGlassBackground(.elevated, in: RoundedRectangle(cornerRadius: 16))
                }
                .contentShape(Rectangle())
                // Blocks the UI while busy; tell VoiceOver it is modal.
                .accessibilityElement(children: .contain)
                .accessibilityAddTraits(.isModal)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: viewModel.busyMessage)
        // Keep alert as fallback for critical errors (AppDelegate turns it
        // into a toast while this window is closed).
        .alert("Error", isPresented: $viewModel.showError) {
            Button("OK") {
                viewModel.dismissError()
            }
        } message: {
            Text(viewModel.errorMessage ?? String(localized: "An unknown error occurred"))
        }
    }

    // Sidebar

    private var sidebarContent: some View {
        @Bindable var navigationState = navigationState
        return List(selection: $navigationState.selectedTab) {
            // Server connections: the shown one as a card, the others compact
            // (they keep running in the background).
            Section {
                ForEach(pool.connections) { connection in
                    if connection.id == pool.activeID {
                        connectionStatusView
                    } else {
                        ServerConnectionRow(connection: connection) {
                            pool.activate(connection.id, navigationState: navigationState)
                        } close: {
                            ConnectionActions.close(connection.id, pool: pool, navigationState: navigationState)
                        }
                    }
                }
                Button {
                    // In the background: the shown connection stays until the
                    // dialog's connect succeeds (pool.pendingConnection).
                    pool.addConnection(navigationState: navigationState, activate: false)
                    navigationState.presentSheet(.connection)
                } label: {
                    Label("Add Server…", systemImage: "plus.circle")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Connect to another server in parallel (⌥⌘K)")
            } header: {
                if pool.hasSeveralConnections {
                    SidebarSectionHeader(title: "Servers", icon: "server.rack")
                }
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))

            // Browse Section
            Section {
                ForEach([NavigationTab.browser, .attributes]) { tab in
                    SidebarNavigationRow(
                        tab: tab,
                        isSelected: navigationState.selectedTab == tab,
                        isEnabled: !tab.requiresConnection || hasSession
                    )
                    .tag(tab)
                }
            } header: {
                SidebarSectionHeader(title: "Browse", icon: "folder")
            }

            // Monitoring Section
            Section {
                ForEach([NavigationTab.subscriptions, .events, .monitor]) { tab in
                    SidebarNavigationRow(
                        tab: tab,
                        isSelected: navigationState.selectedTab == tab,
                        isEnabled: !tab.requiresConnection || hasSession,
                        badge: badgeCount(for: tab),
                        badgeColor: tab == .events ? .red : .accentColor,
                        badgeDescription: badgeDescription(for: tab)
                    )
                    .tag(tab)
                }
            } header: {
                SidebarSectionHeader(title: "Monitor", icon: "waveform.path.ecg")
            }

            // Tools Section
            Section {
                ForEach([NavigationTab.nodeSet, .nodeSetEditor, .professionalEditor, .simulationServer, .history]) { tab in
                    SidebarNavigationRow(
                        tab: tab,
                        isSelected: navigationState.selectedTab == tab,
                        isEnabled: true,
                        status: tab == .simulationServer ? simulationStatus : nil
                    )
                    .tag(tab)
                }
            } header: {
                SidebarSectionHeader(title: "Tools", icon: "wrench.and.screwdriver")
            }

            // Server Info (when connected)
            if viewModel.isConnected {
                Section {
                    serverInfoView
                } header: {
                    SidebarSectionHeader(title: "Server", icon: "server.rack")
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)   // let the window vibrancy show through
        // Tell the split view the sidebar's real width so the column is sized to
        // fit its rows (icons + labels) instead of clipping them when narrow.
        .navigationSplitViewColumnWidth(min: 230, ideal: 250, max: 340)
    }

    /// Alarms of this connection nobody acknowledged yet (active or not).
    private var unacknowledgedAlarmCount: Int {
        viewModel.unacknowledgedAlarmCount
    }

    private func badgeCount(for tab: NavigationTab) -> Int? {
        switch tab {
        case .subscriptions:
            return viewModel.subscriptionCount == 0 ? nil : viewModel.subscriptionCount
        case .events:
            return unacknowledgedAlarmCount == 0 ? nil : unacknowledgedAlarmCount
        case .monitor:
            return viewModel.monitoredItemCount == 0 ? nil : viewModel.monitoredItemCount
        default:
            return nil
        }
    }

    /// Spoken meaning of a badge ("3 subscriptions", not just "3").
    private func badgeDescription(for tab: NavigationTab) -> String? {
        guard let count = badgeCount(for: tab) else { return nil }
        switch tab {
        case .subscriptions: return String(localized: "\(count) subscriptions")
        case .events: return String(localized: "\(count) unacknowledged alarms")
        case .monitor: return String(localized: "\(count) monitored items")
        default: return nil
        }
    }

    /// Running indicator of the built-in simulation server.
    private var simulationStatus: SidebarNavigationRow.Status? {
        let simulation = SimulationServerService.shared
        guard simulation.isRunning else { return nil }
        if simulation.isPublishing || simulation.isSubscribing {
            return .init(color: .purple,
                         description: String(localized: "Simulation server running on \(simulation.endpointURL), PubSub active"))
        }
        return .init(color: .green, description: String(localized: "Simulation server running on \(simulation.endpointURL)"))
    }

    /// Calm traffic-light status; opening the connection dialog is an explicit
    /// action (Connect… button, toolbar, ⌘K, context menu), not a click on it.
    private var connectionStatusView: some View {
        let phase = ConnectionLight.phase(of: viewModel)
        return HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            ConnectionLight(phase: phase, size: 12)
                .padding(.top, 3)

            VStack(alignment: .leading, spacing: 2) {
                Group {
                    if viewModel.isReconnecting {
                        Text(verbatim: ReconnectText.attempt(viewModel.reconnectAttempts))
                    } else if isInterrupted {
                        Text(verbatim: ReconnectText.stopped)
                    } else {
                        Text(viewModel.connectionState.displayName)
                    }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                // "Neuverbindung… (Versuch 3)" wraps in the narrow sidebar.
                .fixedSize(horizontal: false, vertical: true)

                if hasSession, !viewModel.serverUrl.isEmpty {
                    // Name and address: identical PLCs report identical names.
                    Text(verbatim: pool.hasSeveralConnections
                         ? Self.nameAndHost(ServerNaming.displayName(for: viewModel, in: pool),
                                            hostLabel: MainViewModel.hostLabel(for: viewModel.serverUrl))
                         : extractHostname(from: viewModel.serverUrl))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if isInterrupted {
                    reconnectDetails
                }

                if viewModel.isReadOnly {
                    Label("Read-only", systemImage: "lock.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .help(Text("Read-only connection: writing, method calls, alarm acknowledgement, node management and history updates are turned off (Connection ▸ Read-Only Mode)."))
                }

                if viewModel.pendingRestoreCount > 0 {
                    Label("\(viewModel.pendingRestoreCount) items not restored", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .help(Text("Some subscriptions, items or event monitors could not be re-created. Use the context menu to retry or discard them."))
                }
            }

            Spacer(minLength: DesignTokens.Spacing.xs)

            if !hasSession && viewModel.connectionState != .connecting {
                Button("Connect…") {
                    navigationState.presentSheet(.connection)
                }
                .controlSize(.small)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .contextMenu {
            Button(viewModel.isConnected ? "Connection Settings" : "Connect to Server") {
                navigationState.presentSheet(.connection)
            }
            // A secure reconnect stopped on the certificate opens the
            // connection dialog instead of retrying with the old trust.
            if isInterrupted {
                Button(String(localized: "Retry Now")) {
                    ConnectionActions.reconnect(viewModel, pool: pool, navigationState: navigationState)
                }
            } else if viewModel.isConnected || viewModel.resumesReverseConnect {
                // A reverse connection whose reconnect failed listens again.
                Button(String(localized: "connection.reconnect")) {
                    ConnectionActions.reconnect(viewModel, pool: pool, navigationState: navigationState)
                }
            }
            if viewModel.pendingRestoreCount > 0 {
                Button("Retry Restoring Items") { viewModel.opcuaService.retryPendingRestore() }
                Button("Discard Items Not Restored") {
                    for item in viewModel.opcuaService.pendingRestore { viewModel.opcuaService.discardPendingRestore(item.id) }
                }
            }
            if !viewModel.serverUrl.isEmpty {
                Button("Rename Server…") { ConnectionActions.rename(viewModel, pool: pool) }
            }
            Toggle(String(localized: "Read-Only Mode"), isOn: Binding(
                get: { viewModel.isReadOnly },
                set: { ReadOnlyMode.set($0, for: viewModel, pool: pool) }))
            // Disconnect also forgets a remembered reverse connection setup.
            if hasSession || viewModel.connectionState == .connecting || viewModel.resumesReverseConnect {
                Divider()
                Button(String(localized: "connection.disconnect")) {
                    ConnectionActions.disconnect(viewModel, pool: pool, navigationState: navigationState)
                }
            }
            if pool.hasSeveralConnections {
                Divider()
                Button("Close Server Connection") {
                    ConnectionActions.close(pool.activeID, pool: pool, navigationState: navigationState)
                }
            }
        }
    }

    /// Last error, countdown to the next attempt and time since the drop;
    /// ticks only while reconnecting.
    private var reconnectDetails: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(alignment: .leading, spacing: 1) {
                if let next = ReconnectText.nextTry(viewModel.nextReconnectAt, now: context.date) {
                    Text(verbatim: next)
                }
                if let since = viewModel.disconnectedSince {
                    Text("down since \(since.formatted(date: .omitted, time: .standard))")
                }
                if let error = viewModel.lastReconnectError, !error.isEmpty {
                    Text(verbatim: error)
                        .lineLimit(2)
                        .help(Text(verbatim: error))
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }


    /// "Name · host:port"; a name that already shows the host (host:port
    /// before the server reported its name) is not repeated.
    nonisolated static func nameAndHost(_ name: String, hostLabel: String) -> String {
        guard !hostLabel.isEmpty, !name.contains(hostLabel) else { return name }
        return "\(name) · \(hostLabel)"
    }

    private func extractHostname(from url: String) -> String {
        URLUtilities.extractHostname(from: url)
    }


    private var serverInfoView: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let info = viewModel.serverInfo {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(info.applicationName)
                            .font(.caption)
                            .fontWeight(.medium)
                            .lineLimit(1)

                        Text(info.applicationUri)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }

                Divider()

                // Quick stats
                HStack(spacing: 16) {
                    ServerStatBadge(
                        value: "\(viewModel.namespaceArray.count)",
                        label: "Namespaces",
                        icon: "list.number"
                    )

                    ServerStatBadge(
                        value: "\(info.endpoints.count)",
                        label: "Endpoints",
                        icon: "link"
                    )

                    ServerStatBadge(
                        value: "\(viewModel.subscriptionCount)",
                        label: "Subscriptions",
                        icon: "bell"
                    )
                }
            }
        }
        .padding(.vertical, 4)
    }

    // Main Content

    @ViewBuilder
    private var mainContent: some View {
        // Tabs that don't require connection
        if !navigationState.selectedTab.requiresConnection {
            switch navigationState.selectedTab {
            case .nodeSet:
                NodeSetImportView()
            case .nodeSetEditor:
                NodeSetEditorView()
            case .professionalEditor:
                ProfessionalNodeSetEditorView()
            case .simulationServer:
                SimulationServerView()
            case .history:
                DataHistoryView()
            default:
                EmptyView()
            }
        } else if !hasSession && !(navigationState.selectedTab == .monitor && keepsStaleMonitor) {
            disconnectedView
        } else {
            switch navigationState.selectedTab {
            case .browser:
                EnhancedNodeDetailView()
            case .attributes:
                AttributesView()
            case .subscriptions:
                SubscriptionsView()
            case .events:
                EventsView()
            case .monitor:
                // A popped-out monitor lives in its own window; one live
                // monitor at a time.
                if navigationState.isMonitorPoppedOut {
                    MonitorPoppedOutPlaceholder()
                } else {
                    // Item list files import here as in the monitor window;
                    // node drags keep going to the monitor's own target inside.
                    EnhancedDataMonitorView()
                        .workspaceItemListDrop(pool: pool)
                }
            default:
                EmptyView()
            }
        }
    }

    private var disconnectedView: some View {
        VStack(spacing: 0) {
            Spacer()

            VStack(spacing: DesignTokens.Spacing.xxl) {
                // Hero section
                VStack(spacing: DesignTokens.Spacing.lg) {
                    ZStack {
                        Circle()
                            .fill(Color.accentColor.opacity(0.06))
                            .frame(width: 120, height: 120)

                        Circle()
                            .fill(Color.accentColor.opacity(0.04))
                            .frame(width: 88, height: 88)

                        Image(systemName: "server.rack")
                            .font(.system(size: 40, weight: .light))
                            .foregroundStyle(.secondary)
                    }

                    VStack(spacing: DesignTokens.Spacing.sm) {
                        Text("Not Connected")
                            .font(.title2)
                            .fontWeight(.semibold)

                        Text("Connect to an OPC UA server to browse nodes,\nmonitor data, and call methods.")
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .lineSpacing(2)
                    }

                    Button(action: { navigationState.presentSheet(.connection) }) {
                        Label("Connect to Server", systemImage: "bolt.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    if let profile = lastProfile {
                        Button {
                            ConnectionActions.openLastServer(profile, pool: pool, navigationState: navigationState)
                        } label: {
                            Label(String(localized: "Connect to \(profile.displayName)"),
                                  systemImage: "clock.arrow.circlepath")
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: 340)
                        .help(Text("Opens the connection dialog with the settings of \(profile.url)"))
                        .accessibilityHint(Text("Opens the connection dialog with this server's saved settings"))
                    }
                }

                // Separator
                HStack(spacing: DesignTokens.Spacing.md) {
                    Rectangle()
                        .fill(Color.separator)
                        .frame(height: 1)
                    // One line between the rules, also with the longer German text.
                    Text("Or use offline tools")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                        .tracking(0.5)
                        .lineLimit(1)
                        .fixedSize()
                    Rectangle()
                        .fill(Color.separator)
                        .frame(height: 1)
                }
                .frame(maxWidth: 400)

                // Tool cards
                VStack(spacing: DesignTokens.Spacing.md) {
                    HStack(spacing: DesignTokens.Spacing.md) {
                        OfflineToolCard(
                            icon: "doc.badge.plus",
                            title: "Import NodeSet",
                            subtitle: "Load XML files",
                            color: .blue
                        ) {
                            navigationState.selectedTab = .nodeSet
                        }

                        OfflineToolCard(
                            icon: "doc.text.magnifyingglass",
                            title: "NodeSet Editor",
                            subtitle: "Edit and explore",
                            color: .purple
                        ) {
                            navigationState.selectedTab = .nodeSetEditor
                        }

                        OfflineToolCard(
                            icon: "clock.arrow.circlepath",
                            title: "Data History",
                            subtitle: "Past recordings",
                            color: .orange
                        ) {
                            navigationState.selectedTab = .history
                        }
                    }

                    // Professional editor - featured card
                    Button {
                        navigationState.selectedTab = .professionalEditor
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.md) {
                            ZStack {
                                RoundedRectangle(cornerRadius: DesignTokens.Radius.sm)
                                    .fill(Color.accentColor.opacity(0.12))
                                    .frame(width: 40, height: 40)

                                Image(systemName: "cube.transparent.fill")
                                    .font(.system(size: 18))
                                    .foregroundStyle(Color.accentColor)
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text("Professional NodeSet Editor")
                                    .font(.subheadline)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(.primary)

                                Text("Full OPC UA modeling with Types, Events, State Machines, and Programs")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Spacer()

                            Image(systemName: "arrow.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(DesignTokens.Spacing.md)
                        // As wide as the row of three tool cards above.
                        .frame(maxWidth: 3 * OfflineToolCard.width + 2 * DesignTokens.Spacing.md)
                        .background(.regularMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                                .strokeBorder(Color.accentColor.opacity(0.2), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // Toolbar

    /// The toolbar refresh re-reads the selected Variable, so it only sits on
    /// the tabs that show one (Browser, Attributes); ⇧⌘R does the same.
    private var showsRefreshButton: Bool {
        navigationState.selectedTab == .browser || navigationState.selectedTab == .attributes
    }

    private var canRefreshValue: Bool {
        viewModel.isConnected && viewModel.selectedNode?.nodeClass == .variable
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            connectToolbarButton
        }

        if hasSession && showsRefreshButton {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await viewModel.refreshCurrentValue() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help(Text("Read the selected variable's value again (⇧⌘R)"))
                .accessibilityLabel(Text("Refresh Value"))
                .disabled(!canRefreshValue)
            }
        }

        ToolbarItem(placement: .automatic) {
            monitorPanelToolbarButton
        }

        ToolbarItem(placement: .automatic) {
            Button {
                openWindow(id: WindowID.about)
            } label: {
                Image(systemName: "info.circle")
            }
            .help(Text("About iOPCPlayer"))
            .accessibilityLabel(Text("About iOPCPlayer"))
        }
    }

    /// Static label and help: toolbar items that change with state cause
    /// extra toolbar update passes.
    private var monitorPanelToolbarButton: some View {
        Button {
            navigationState.showMonitorPanel.toggle()
        } label: {
            Image(systemName: "chart.xyaxis.line")
        }
        .help(Text("Show or hide the Data Monitor panel"))
        .accessibilityLabel(Text("Data Monitor Panel"))
    }

    /// Side panel content; avoids a second live monitor next to the tab.
    @ViewBuilder
    private var monitorPanel: some View {
        if !hasSession && !keepsStaleMonitor {
            EmptyStateView(icon: "bolt.slash", title: "Not Connected",
                           message: "Connect to a server to monitor data.")
        } else if navigationState.isMonitorPoppedOut {
            // One live monitor at a time: search, selection and pause are shared.
            MonitorPanelPoppedOutPlaceholder()
        } else {
            EnhancedDataMonitorView(placement: effectivePanelPosition == .top ? .topPanel : .panel)
                .workspaceItemListDrop(pool: pool)
        }
    }

    // Pulled out of the ToolbarContentBuilder so the conditional label/help
    // strings don't blow up the builder's type-checking budget.
    private var connectToolbarButton: some View {
        let title: LocalizedStringKey = hasSession
            ? "Connection Settings" : "Connect to Server"
        return Button {
            navigationState.presentSheet(.connection)
        } label: {
            Image(systemName: hasSession ? "bolt.fill" : "bolt.slash")
        }
        .help(Text(title))
        .accessibilityLabel(Text(title))
    }
}

// Sidebar Supporting Views

struct SidebarSectionHeader: View {
    // LocalizedStringKey so the section titles ("Browse"/"Monitor"/"Tools")
    // localize via the String Catalog; .textCase handles the uppercasing so we
    // don't pre-uppercase a String (which would bypass localization).
    let title: LocalizedStringKey
    let icon: String

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xs + 2) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.tertiary)
                // Same width for every glyph, so the titles line up.
                .frame(width: 12, alignment: .center)

            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .tracking(0.8)
        }
    }
}

struct SidebarNavigationRow: View {
    /// Small status dot next to the title (e.g. simulation server running).
    struct Status {
        let color: Color
        let description: String
    }

    let tab: NavigationTab
    let isSelected: Bool
    let isEnabled: Bool
    var badge: Int? = nil
    var badgeColor: Color = .accentColor
    /// Spoken meaning of the badge ("3 subscriptions").
    var badgeDescription: String? = nil
    var status: Status? = nil

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm + 2) {
            // Icon with colored background when selected
            ZStack {
                if isSelected {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.accentColor.opacity(0.15))
                        .frame(width: 24, height: 24)
                }

                Image(systemName: tab.icon)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(iconColor)
                    .frame(width: 24)
            }

            Text(tab.localizedTitle)
                .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isEnabled ? .primary : .secondary)

            if let status {
                Circle()
                    .fill(status.color)
                    .frame(width: 7, height: 7)
                    .help(Text(verbatim: status.description))
            }

            Spacer()

            if let badge = badge, badge > 0 {
                // Inverted on the selected row: the selection tint would
                // otherwise wash the colored capsule out behind white text.
                Text("\(badge)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(isSelected ? badgeColor : .white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(isSelected ? Color.white : badgeColor))
            }

            if !isEnabled {
                Image(systemName: "bolt.slash")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
        }
        .opacity(isEnabled ? 1.0 : 0.5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: tab.localizedTitle))
        .accessibilityValue(Text(verbatim: accessibilityValue))
        .accessibilityHint(isEnabled ? Text(verbatim: "") : Text("Requires a server connection"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var accessibilityValue: String {
        [badgeDescription ?? badge.map { "\($0)" }, status?.description]
            .compactMap { $0 }
            .joined(separator: ", ")
    }

    private var iconColor: Color {
        if !isEnabled {
            return .secondary
        }
        return isSelected ? .accentColor : .secondary
    }
}

/// Offline tool card for the disconnected view
struct OfflineToolCard: View {
    static let width: CGFloat = 136

    let icon: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    var color: Color = .blue
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: DesignTokens.Spacing.sm) {
                ZStack {
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.sm)
                        .fill(color.opacity(isHovered ? 0.18 : 0.1))
                        .frame(width: 44, height: 44)

                    Image(systemName: icon)
                        .font(.system(size: 20))
                        .foregroundStyle(color)
                }

                VStack(spacing: 2) {
                    Text(title)
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)

                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
            }
            // Top aligned: a two-line subtitle no longer moves the icon down.
            .padding(.top, DesignTokens.Spacing.md)
            .padding(.horizontal, DesignTokens.Spacing.xs)
            .frame(width: Self.width, height: 108, alignment: .top)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                    .strokeBorder(isHovered ? color.opacity(0.3) : Color.primary.opacity(0.06), lineWidth: 1)
            )
            .scaleEffect(isHovered ? 1.02 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(DesignTokens.Animation.spring) {
                isHovered = hovering
            }
        }
    }
}

struct ServerStatBadge: View {
    let value: String
    let label: LocalizedStringKey
    let icon: String

    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(.secondary)

            Text(value)
                .font(.caption)
                .fontWeight(.semibold)

            Text(label)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(verbatim: value))
    }
}

// Background connections

/// A server connection in the background: light, name, state; click shows it.
private struct ServerConnectionRow: View {
    let connection: ServerConnection
    let activate: () -> Void
    let close: () -> Void
    @Environment(ConnectionPool.self) private var pool
    @Environment(NavigationState.self) private var navigationState

    var body: some View {
        let viewModel = connection.viewModel
        let phase = ConnectionLight.phase(of: viewModel)
        let name = ServerNaming.displayName(for: viewModel, in: pool)
        let alarms = viewModel.unacknowledgedAlarmCount
        let stopped = AttentionRules.reconnectStopped(viewModel)
        let interrupted = viewModel.isReconnecting || stopped
        let state = viewModel.isReconnecting
            ? ReconnectText.attempt(viewModel.reconnectAttempts)
            : stopped ? ReconnectText.stopped : viewModel.connectionState.displayName
        Button(action: activate) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                ConnectionLight(phase: phase, size: 9)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: name)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Text(verbatim: "\(state) · \(MainViewModel.hostLabel(for: viewModel.serverUrl))")
                        .font(.caption2)
                        .foregroundStyle(stopped ? Color.statusError : viewModel.isReconnecting ? Color.statusConnecting : .secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if viewModel.isReadOnly {
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .help(Text("Read-only connection"))
                }
                if viewModel.isConnected && viewModel.persistToDatabase {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 6, height: 6)
                        .help(Text("Recording to the local history"))
                }
                if alarms > 0 {
                    Text(verbatim: "\(alarms)")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .background(Capsule().fill(.red))
                        .help(Text("\(alarms) unacknowledged alarms"))
                }
                if viewModel.monitoredItemCount > 0 {
                    Text(verbatim: "\(viewModel.monitoredItemCount)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .help(Text("\(viewModel.monitoredItemCount) monitored items"))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text(verbatim: viewModel.lastReconnectError.map { "\(viewModel.serverUrl)\n\($0)" } ?? viewModel.serverUrl))
        .accessibilityLabel(Text(verbatim: "\(name), \(state)"))
        .accessibilityValue(Text(verbatim: accessibilityValue(alarms: alarms, viewModel: viewModel)))
        .accessibilityHint(Text("Shows this server in the window"))
        .contextMenu {
            Button("Show", action: activate)
            if interrupted {
                // A reconnect stopped on the certificate opens the dialog.
                Button(String(localized: "Retry Now")) {
                    ConnectionActions.reconnect(viewModel, pool: pool, navigationState: navigationState)
                }
            }
            if !viewModel.serverUrl.isEmpty {
                Button("Rename Server…") { ConnectionActions.rename(viewModel, pool: pool) }
            }
            Toggle(String(localized: "Read-Only Mode"), isOn: Binding(
                get: { viewModel.isReadOnly },
                set: { ReadOnlyMode.set($0, for: viewModel, pool: pool) }))
            if viewModel.isConnected || interrupted {
                Button(String(localized: "connection.disconnect")) {
                    ConnectionActions.disconnect(viewModel, pool: pool, navigationState: navigationState)
                }
            }
            Divider()
            Button("Close Server Connection", action: close)
        }
    }

    /// Alarms, read-only mode and recording, spoken after name and state.
    private func accessibilityValue(alarms: Int, viewModel: MainViewModel) -> String {
        var parts: [String] = []
        if alarms > 0 { parts.append(String(localized: "\(alarms) unacknowledged alarms")) }
        if viewModel.isReadOnly { parts.append(String(localized: "Read-only connection")) }
        if viewModel.isConnected && viewModel.persistToDatabase { parts.append(String(localized: "Recording")) }
        return parts.joined(separator: ", ")
    }
}

// Preview

#Preview {
    MainContentView()
        .environment(MainViewModel())
        .environment(NavigationState())
        .environment(ConnectionPool())
}
