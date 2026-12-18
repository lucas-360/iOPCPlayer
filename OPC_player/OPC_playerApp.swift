//
//  OPC_playerApp.swift
//  OPC_player
//
//  Main application entry point
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers
import UserNotifications

struct OPC_playerApp: App {
    static let mainWindowID = "main"

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// All server connections; menus and windows work on the active one.
    /// Owned by the app delegate, which also needs them to quit in order.
    private var pool: ConnectionPool { appDelegate.pool }
    private var navigationState: NavigationState { appDelegate.navigationState }
    private var viewModel: MainViewModel { pool.activeViewModel }
    @AppStorage("appearance") private var appearance: AppAppearance = .system
    /// Bumped by File ▸ Open Recent ▸ Clear Menu (the system list is not observable).
    @State private var recentDocumentsRevision = 0
    /// Connection profiles behind File ▸ Open Recent and the dialog's Recent
    /// Servers; observed so renames and new connects update the menu.
    @AppStorage(NavigationState.recentServersKey) private var recentServersData = Data()

    /// Which server an auxiliary window shows, once there are several.
    private var serverSubtitle: String {
        pool.hasSeveralConnections ? ServerNaming.displayName(for: viewModel, in: pool) : ""
    }

    var body: some Scene {
        // A single-instance Window, not a WindowGroup: a second main window
        // would duplicate the sheet and alert hosts bound to the same
        // NavigationState flags (state restoration, reopen while hidden).
        Window(Text(verbatim: "iOPCPlayer"), id: Self.mainWindowID) {
            MainContentView()
                .environment(viewModel)
                .environment(navigationState)
                .environment(pool)
                // Fits a 13" display with larger text (1024 × 665 points);
                // wide tabs scroll or compress below their ideal size.
                .frame(minWidth: 980, minHeight: 640)
                .preferredColorScheme(appearance.colorScheme)
                // Tahoe: translucent window so Liquid Glass reads with real depth.
                .translucentWindowChrome()
                // Warm the iCloud ubiquity container once at launch so the first
                // NodeSet "Save to iCloud" doesn't hit a cold false-negative.
                .task { await CloudNodeSetStore.shared.refreshAvailability() }
        }
        // Opens at launch even when the last session quit with it closed.
        .defaultLaunchBehavior(.presented)
        // The Window menu has its own Main Window item (⌘0); drops only the
        // automatic duplicate of this scene, the commands below stay.
        .commandsRemoved()
        .commands {
            fileCommands
            // The app does not print; dropping Page Setup… also frees ⇧⌘P for
            // Subscription > Pause Publishing.
            CommandGroup(replacing: .printItem) {}
            // One About: the app's own window (also from the toolbar).
            CommandGroup(replacing: .appInfo) { AboutMenuButton() }
            connectionCommands
            CommandGroup(after: .pasteboard) { editFindCommands }
            viewCommands
            subscriptionCommands
            windowCommands
            helpCommands
            WorkspaceCommands(pool: pool, navigationState: navigationState)
        }
        // Lock the window's minimum to the content's minimum size, so it can't be
        // shrunk to a point where content is hidden or clipped.
        .windowResizability(.contentMinSize)

        Settings {
            SettingsView()
                .environment(viewModel)
                .environment(pool)
                .environment(navigationState)
                .preferredColorScheme(appearance.colorScheme)
                .withToasts()
        }
        .windowResizability(.contentMinSize)

        // Hosts the Professional Editor, so it carries that name (not the
        // classic "NodeSet Editor" tab's).
        Window(String(localized: "tab.professionalEditor"), id: WindowID.nodeSetEditor) {
            ProfessionalNodeSetEditorView()
                .environment(viewModel)
                .environment(navigationState)
                .environment(pool)
                .frame(minWidth: 1180, minHeight: 740)
                .preferredColorScheme(appearance.colorScheme)
                .windowDocumentEdited(viewModel.nodeSetEditorVM.hasUnsavedChanges)
                .withToasts()
        }
        .keyboardShortcut("e", modifiers: [.command, .option])
        .windowResizability(.contentMinSize)

        // Data Monitor popped out of the main window; closing it docks it back.
        Window(String(localized: "Data Monitor"), id: WindowID.monitor) {
            // Follows the server shown in the main window. No .id reset on
            // the root: the window's lifecycle (isMonitorPoppedOut) must not
            // restart on a server switch; MonitorWindowView renews only its
            // content per connection.
            MonitorWindowView()
                .navigationSubtitle(serverSubtitle)
                // CSV/JSON item lists dropped onto the window are imported.
                .workspaceItemListDrop(pool: pool)
                .environment(viewModel)
                .environment(navigationState)
                .environment(pool)
                .frame(minWidth: 640, minHeight: 420)
                .preferredColorScheme(appearance.colorScheme)
                // Shows toasts while key, also with the main window closed.
                .withToasts()
        }
        .defaultSize(width: 1000, height: 700)
        .windowResizability(.contentMinSize)
        // The Window menu has its own item (connection-aware); no automatic duplicate.
        .commandsRemoved()

        // Every method and program of the server, callable with typed inputs.
        Window(String(localized: "Methods & Programs"), id: WindowID.methodExplorer) {
            // Follows the server shown in the main window. No .id reset: the
            // view picks the connection's model from ExplorerStore, so a
            // server switch keeps scan, inputs and call history.
            MethodExplorerView()
                // Alias-aware; identical servers get their host:port.
                .navigationSubtitle(pool.hasSeveralConnections ? ServerNaming.displayName(for: viewModel, in: pool) : "")
                .environment(viewModel)
                .environment(navigationState)
                .environment(pool)
                .frame(minWidth: 900, minHeight: 560)
                .preferredColorScheme(appearance.colorScheme)
                // Shows toasts while key, also with the main window closed.
                .withToasts()
        }
        .defaultSize(width: 1200, height: 780)
        .windowResizability(.contentMinSize)
        // The Window menu has its own item (connection-aware); no automatic duplicate.
        .commandsRemoved()

        // Every variable of the server with live values and change logging.
        Window(String(localized: "Data Points"), id: WindowID.dataPointExplorer) {
            // Follows the server shown in the main window; scan, details and
            // filters stay per connection (ExplorerStore), no .id reset.
            DataPointExplorerView()
                // Alias-aware; identical servers get their host:port.
                .navigationSubtitle(pool.hasSeveralConnections ? ServerNaming.displayName(for: viewModel, in: pool) : "")
                .environment(viewModel)
                .environment(navigationState)
                .environment(pool)
                .frame(minWidth: 900, minHeight: 560)
                .preferredColorScheme(appearance.colorScheme)
                // Shows toasts while key, also with the main window closed.
                .withToasts()
        }
        .defaultSize(width: 1200, height: 780)
        .windowResizability(.contentMinSize)
        // The Window menu has its own item (connection-aware); no automatic duplicate.
        .commandsRemoved()

        // Read benchmark and long-run connection monitor. Shows the server of
        // the main window; each connection keeps its own run (no .id here:
        // the view swaps per connection inside, and a running test survives
        // switching servers).
        Window(String(localized: "Performance Test"), id: WindowID.performanceTest) {
            PerformanceTestView()
                .navigationSubtitle(serverSubtitle)
                .environment(viewModel)
                .environment(navigationState)
                .environment(pool)
                .frame(minWidth: 820, minHeight: 560)
                .preferredColorScheme(appearance.colorScheme)
                .withToasts()
        }
        .defaultSize(width: 1040, height: 700)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        // Load test against several servers at once, with its own sessions;
        // the model outlives the window, closing it asks while a run goes on.
        Window(String(localized: "Multi-Server Stress Test"), id: WindowID.stressTest) {
            MultiServerStressTestView()
                .environment(viewModel)
                .environment(navigationState)
                .environment(pool)
                .frame(minWidth: 900, minHeight: 600)
                .preferredColorScheme(appearance.colorScheme)
                .withToasts()
        }
        .defaultSize(width: 1180, height: 760)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        // Monitored items of every connection in one table (Window menu).
        Window(String(localized: "All Servers Monitor"), id: WindowID.crossServerMonitor) {
            CrossServerMonitorView()
                .environment(viewModel)
                .environment(navigationState)
                .environment(pool)
                .frame(minWidth: 760, minHeight: 480)
                .preferredColorScheme(appearance.colorScheme)
                .withToasts()
        }
        .defaultSize(width: 1100, height: 720)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        // Dedicated Help window, opened from the Help menu like a native app.
        Window("iOPCPlayer Help", id: WindowID.help) {
            HelpView()
                .frame(minWidth: 820, minHeight: 560)
                .preferredColorScheme(appearance.colorScheme)
        }
        .defaultSize(width: 980, height: 680)
        .windowResizability(.contentMinSize)

        // About: the only About entry point (Application menu, toolbar);
        // works without the main window.
        Window(String(localized: "About iOPCPlayer"), id: WindowID.about) {
            AboutView()
                .preferredColorScheme(appearance.colorScheme)
        }
        .defaultSize(width: 620, height: 560)
        .windowResizability(.contentMinSize)
        .commandsRemoved()
    }

    // File

    // File commands call the view models directly (no NavigationState relay
    // via ContentView), so they also work while the main window is closed.
    @CommandsBuilder
    private var fileCommands: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(String(localized: "menu.file.newNodeSet")) {
                newNodeSet()
            }
            .keyboardShortcut("n", modifiers: [.command])

            Button(String(localized: "menu.file.openNodeSet")) {
                openNodeSet()
            }
            .keyboardShortcut("o", modifiers: [.command])

            // Merging is its own command; ⌘O always opens (replaces).
            Button(String(localized: "Import into Project…")) {
                importIntoProject()
            }
            .keyboardShortcut("i", modifiers: [.command, .option, .shift])

            Menu(String(localized: "menu.file.openRecent")) {
                recentMenuContent
            }

            Divider()

            Button(String(localized: "Save NodeSet")) {
                save(as: false)
            }
            .keyboardShortcut("s", modifiers: [.command])
            .disabled(!viewModel.hasActiveNodeSet)

            Button(String(localized: "menu.file.saveNodeSetAs")) {
                save(as: true)
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(!viewModel.hasActiveNodeSet)

            Divider()

            Button(String(localized: "menu.file.exportCpp")) {
                Task {
                    guard let url = await pickFolderToSave() else { return }
                    await viewModel.exportCppBundle(to: url)
                }
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(!viewModel.hasActiveNodeSet)

            // Only when the build carries the iCloud container entitlement
            // and iCloud Drive is reachable; otherwise the entry is hidden.
            if CloudNodeSetStore.shared.isAvailable {
                Button(String(localized: "menu.file.saveToICloud")) {
                    Task { await viewModel.saveNodeSetToICloud() }
                }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(!viewModel.hasActiveNodeSet)
            }
        }
    }

    /// Servers (open in the connection dialog) and NodeSet files.
    @ViewBuilder
    private var recentMenuContent: some View {
        // Re-read on open/save (documentURL) and after Clear Menu.
        let _ = recentDocumentsRevision
        let _ = viewModel.nodeSetEditorVM.documentURL
        // The dialog's profiles plus URLs only the menu knows: one list for both.
        let servers = ConnectionProfileStore.merged(ConnectionProfileStore.decode(recentServersData),
                                                    withRecentURLs: navigationState.recentConnections)
        let documents = NSDocumentController.shared.recentDocumentURLs
        if servers.isEmpty && documents.isEmpty {
            Text(String(localized: "menu.file.noRecent")).disabled(true)
        } else {
            if !servers.isEmpty {
                Section(String(localized: "Servers")) {
                    ForEach(servers) { profile in
                        // Never connect directly: that would skip the trust
                        // prompt. The dialog loads the server's profile instead.
                        // With ⌥ the running connection stays and a parallel
                        // one is added.
                        MainWindowCommand(title: ServerNaming.recentTitle(for: profile)) {
                            openRecentServer(profile,
                                             asAdditionalConnection: NSEvent.modifierFlags.contains(.option))
                        }
                    }
                    // The ⌥ variant is not discoverable on its own.
                    if activeConnectionInUse {
                        Menu(String(localized: "Open as Additional Connection")) {
                            ForEach(servers) { profile in
                                MainWindowCommand(title: ServerNaming.recentTitle(for: profile)) {
                                    openRecentServer(profile, asAdditionalConnection: true)
                                }
                            }
                        }
                    }
                }
            }
            if !documents.isEmpty {
                Section(String(localized: "NodeSets")) {
                    ForEach(documents, id: \.self) { url in
                        Button(url.lastPathComponent) {
                            openRecentNodeSet(url)
                        }
                        .help(Text(verbatim: url.path(percentEncoded: false)))
                    }
                }
            }
            Divider()
            Button(String(localized: "menu.file.clearRecent")) {
                // Also forgets the passwords and certificate files saved for
                // the cleared servers.
                ConnectionActions.clearRecentServers(navigationState: navigationState)
                NSDocumentController.shared.clearRecentDocuments(nil)
                recentDocumentsRevision += 1
            }
        }
    }

    private func newNodeSet() {
        let editor = viewModel.nodeSetEditorVM
        // Asks first when the open project has unsaved changes.
        guard editor.createProject(name: "Untitled", namespaceUri: "http://example.org/UA/Untitled/",
                                   version: "1.0.0") else { return }
        navigationState.selectedTab = .professionalEditor
        ToastManager.shared.success(String(localized: "New NodeSet Created"),
                                    message: String(localized: "Start modelling in the Professional Editor."))
    }

    private func openNodeSet() {
        let editor = viewModel.nodeSetEditorVM
        // Ask before the open panel, not after the user picked a file.
        guard editor.confirmDiscardIfNeeded(.open) else { return }
        Task {
            guard let url = await pickFileToOpen(types: [.xml]) else { return }
            await open(url, discardingChanges: true)
        }
    }

    private func openRecentNodeSet(_ url: URL) {
        Task { await open(url, discardingChanges: false) }
    }

    private func open(_ url: URL, discardingChanges: Bool) async {
        let editor = viewModel.nodeSetEditorVM
        guard await editor.openNodeSet(from: url, discardingChanges: discardingChanges) else {
            if let error = editor.errorMessage {
                ToastManager.shared.error(String(localized: "Could not open \(url.lastPathComponent)"), message: error)
            }
            return
        }
        navigationState.selectedTab = .professionalEditor
        if let first = editor.importWarnings.first {
            ToastManager.shared.warning(
                String(localized: "NodeSet opened with warnings"),
                message: String(localized: "\(editor.importWarnings.count) items in \(url.lastPathComponent) could not be imported. First: \(first)"))
        } else {
            ToastManager.shared.success(String(localized: "NodeSet Opened"),
                                        message: String(localized: "\(url.lastPathComponent) replaced the previous project."))
        }
    }

    private func importIntoProject() {
        Task {
            guard let url = await pickFileToOpen(types: [.xml]) else { return }
            let editor = viewModel.nodeSetEditorVM
            let hadProject = editor.currentProject != nil
            let result = await editor.importIntoProject(from: url)
            guard hadProject else {
                // Without a project the file was opened instead.
                if editor.currentProject != nil {
                    navigationState.selectedTab = .professionalEditor
                    ToastManager.shared.success(String(localized: "NodeSet Opened"),
                                                message: String(localized: "No project was open, so \(url.lastPathComponent) was opened."))
                } else if let error = editor.errorMessage {
                    ToastManager.shared.error(String(localized: "Import Failed"), message: error)
                }
                return
            }
            if let result {
                // Only a successful merge switches to the editor.
                navigationState.selectedTab = .professionalEditor
                ToastManager.shared.success(
                    String(localized: "Merged into the project"),
                    message: String(localized: "\(result.added) nodes added, \(result.skipped) skipped (NodeId exists) from \(url.lastPathComponent). Save As to keep the merged model."))
            } else if let error = editor.errorMessage {
                ToastManager.shared.error(String(localized: "Import Failed"), message: error)
            }
        }
    }

    /// ⌘S / ⇧⌘S: the classic editor's NodeSet while that tab is in front,
    /// otherwise the Professional Editor project.
    private func save(as saveAs: Bool) {
        let editor = viewModel.nodeSetEditorVM
        let classic = viewModel.classicNodeSetVM
        let classicInFront = navigationState.selectedTab == .nodeSetEditor && MainWindow.isKey
        Task {
            if let nodeSet = classic.selectedNodeSet, classicInFront || editor.currentProject == nil {
                if saveAs { await classic.saveAs(nodeSet) } else { await classic.save(nodeSet) }
            } else if editor.currentProject != nil {
                if saveAs { await editor.saveAs() } else { await editor.save() }
            }
        }
    }

    /// The shown connection talks to a server (or waits to reconnect).
    private var activeConnectionInUse: Bool {
        let active = viewModel
        return active.isConnected || active.isReconnecting || active.connectionState == .connecting
            || active.isReconnectStopped
    }

    /// A recent server from File ▸ Open Recent: shown if already open,
    /// otherwise prepared in the connection dialog with its profile, in a new
    /// parallel connection when asked for.
    private func openRecentServer(_ profile: ConnectionProfile, asAdditionalConnection: Bool) {
        // The pool counts a stopped reconnect as "in use" (RecentServerRoute)
        // and adds a parallel connection in the background.
        pool.openRecentServer(profile.url, profileID: profile.id, asAdditionalConnection: asAdditionalConnection,
                              navigationState: navigationState)
    }

    // Connection

    /// Disconnect is meaningful while connected, connecting (aborts the
    /// attempt), auto-reconnecting, after the reconnect stopped, or while a
    /// remembered reverse connection waits to listen again (drops it, as in
    /// the sidebar and status bar).
    private var canDisconnect: Bool {
        viewModel.isConnected || viewModel.connectionState == .connecting || viewModel.isReconnecting
            || AttentionRules.reconnectStopped(viewModel) || viewModel.resumesReverseConnect
    }

    /// Reconnect keeps the workspace; while the automatic reconnect waits
    /// (or after it stopped with the client kept) it means "try now". A
    /// reverse connection whose manual reconnect failed can listen again.
    private var canReconnect: Bool {
        viewModel.isConnected || viewModel.isReconnecting || viewModel.isReconnectStopped
            || viewModel.resumesReverseConnect
    }

    @CommandsBuilder
    private var connectionCommands: some Commands {
        CommandMenu(String(localized: "menu.connection")) {
            MainWindowCommand(title: String(localized: "connection.connectEllipsis"), key: "k") {
                navigationState.presentSheet(.connection)
            }

            MainWindowCommand(title: String(localized: "Add Server Connection…"), key: "k",
                              modifiers: [.command, .option]) {
                // In the background: the shown connection (and the explorer
                // windows) stay until the new one has connected.
                pool.addConnection(navigationState: navigationState, activate: false)
                navigationState.presentSheet(.connection)
            }

            Button(String(localized: "connection.disconnect")) {
                ConnectionActions.disconnect(viewModel, pool: pool, navigationState: navigationState)
            }
            .keyboardShortcut("k", modifiers: [.command, .shift])
            .disabled(!canDisconnect)

            Button(String(localized: "Close Server Connection")) {
                ConnectionActions.close(pool.activeID, pool: pool, navigationState: navigationState)
            }
            .keyboardShortcut("k", modifiers: [.command, .option, .shift])
            .disabled(!pool.hasSeveralConnections)

            // Per connection; can be set before connecting (live plants).
            ReadOnlyModeCommand(viewModel: viewModel, pool: pool)

            Menu(String(localized: "Servers")) {
                ForEach(pool.connections) { connection in
                    ServerMenuItem(title: ServerNaming.displayName(for: connection.viewModel, in: pool),
                                   connection: connection, isActive: connection.id == pool.activeID) {
                        pool.activate(connection.id, navigationState: navigationState)
                    }
                }
                Divider()
                Button(String(localized: "Next Server")) {
                    pool.cycle(by: 1, navigationState: navigationState)
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .disabled(!pool.hasSeveralConnections)
                Button(String(localized: "Previous Server")) {
                    pool.cycle(by: -1, navigationState: navigationState)
                }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                .disabled(!pool.hasSeveralConnections)
            }

            Divider()

            MainWindowCommand(title: String(localized: "connection.discover"), key: "d") {
                // Same dialog, but it starts endpoint discovery on appear.
                navigationState.presentSheet(.discoverServers)
            }

            MainWindowCommand(title: String(localized: "connection.serverInfo"), key: "i") {
                navigationState.presentSheet(.serverInfo)
            }
            .disabled(!viewModel.isConnected)

            // Own window: the long-run monitor keeps measuring while you work.
            OpenWindowButton(title: String(localized: "Performance Test…"), id: WindowID.performanceTest,
                             key: nil, enabled: viewModel.isConnected)

            // No shortcut: ⌥⌘T is the system's Show/Hide Toolbar.
            OpenWindowButton(title: String(localized: "Multi-Server Stress Test…"), id: WindowID.stressTest,
                             key: nil, enabled: true)

            MainWindowCommand(title: String(localized: "Query…")) {
                navigationState.presentSheet(.query)
            }
            .disabled(!viewModel.isConnected)

            Button(viewModel.isReconnecting
                   || (canReconnect && !viewModel.isConnected && !viewModel.resumesReverseConnect)
                   ? String(localized: "Retry Now")
                   : String(localized: "connection.reconnect")) {
                // A secure reconnect stopped on the certificate opens the
                // connection dialog instead of retrying with the old trust.
                ConnectionActions.reconnect(viewModel, pool: pool, navigationState: navigationState)
            }
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(!canReconnect)

            Divider()

            // Client certificate and trusted servers; works without a connection.
            MainWindowCommand(title: String(localized: "Certificates…")) {
                navigationState.presentSheet(.certificateTrust)
            }

            Divider()

            SimulationServerCommand(viewModel: viewModel)
        }
    }

    // Edit (Find)

    @ViewBuilder
    private var editFindCommands: some View {
        Divider()
        FindNodeCommand(viewModel: viewModel, navigationState: navigationState)
    }

    // View

    @CommandsBuilder
    private var viewCommands: some Commands {
        CommandGroup(after: .sidebar) {
            Button(navigationState.showSidebar
                   ? String(localized: "menu.view.hideSidebar")
                   : String(localized: "menu.view.showSidebar")) {
                navigationState.showSidebar.toggle()
            }
            .keyboardShortcut("s", modifiers: [.command, .control])

            Button(navigationState.showStatusBar
                   ? String(localized: "menu.view.hideStatusBar")
                   : String(localized: "menu.view.showStatusBar")) {
                navigationState.showStatusBar.toggle()
            }

            Divider()

            MainWindowCommand(title: String(localized: "tab.browser"), key: "1") {
                navigationState.selectedTab = .browser
            }

            MainWindowCommand(title: String(localized: "tab.attributes"), key: "2") {
                navigationState.selectedTab = .attributes
            }

            MainWindowCommand(title: String(localized: "tab.subscriptions"), key: "3") {
                navigationState.selectedTab = .subscriptions
            }

            MainWindowCommand(title: String(localized: "tab.events"), key: "4") {
                navigationState.selectedTab = .events
            }

            MainWindowCommand(title: String(localized: "tab.monitor"), key: "5") {
                navigationState.selectedTab = .monitor
            }

            MainWindowCommand(title: String(localized: "tab.history"), key: "6") {
                navigationState.selectedTab = .history
            }

            MainWindowCommand(title: String(localized: "tab.simulationServer"), key: "7") {
                navigationState.selectedTab = .simulationServer
            }

            Divider()

            MainWindowCommand(title: navigationState.showMonitorPanel
                              ? String(localized: "Hide Data Monitor Panel")
                              : String(localized: "Show Data Monitor Panel"),
                              key: "5", modifiers: [.command, .option]) {
                navigationState.showMonitorPanel.toggle()
            }
        }
    }

    // Subscription

    /// ⇧⌘R reads a value, so it needs a selected Variable node.
    private var canRefreshValue: Bool {
        viewModel.isConnected && viewModel.selectedNode?.nodeClass == .variable
    }

    @CommandsBuilder
    private var subscriptionCommands: some Commands {
        CommandMenu(String(localized: "menu.subscription")) {
            MainWindowCommand(title: String(localized: "menu.subscription.new"), key: "n",
                              modifiers: [.command, .shift]) {
                navigationState.presentSheet(.newSubscription)
                navigationState.selectedTab = .subscriptions
            }
            .disabled(!viewModel.isConnected)

            PausePublishingCommand(viewModel: viewModel, navigationState: navigationState)

            Divider()

            Button(String(localized: "menu.subscription.refresh")) {
                Task { await viewModel.refreshCurrentValue() }
            }
            // ⇧⌘R: ⌘R is the browser AddressBar refresh (KeyboardShortcuts.refresh),
            // ⌥⌘R is Reconnect — so this avoids shadowing either.
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(!canRefreshValue)

            ClearEventsCommand(viewModel: viewModel)
        }
    }

    // Window

    @CommandsBuilder
    private var windowCommands: some Commands {
        // Reopen the main window after it has been closed. Without this there is
        // no way back to the UI, since File ▸ New is repurposed for NodeSets.
        CommandGroup(after: .windowArrangement) {
            ShowMainWindowButton()
            Divider()
            OpenWindowButton(title: String(localized: "Methods & Programs"), id: WindowID.methodExplorer,
                             key: "m", enabled: viewModel.isConnected)
            DataPointsWindowButton(navigationState: navigationState, enabled: viewModel.isConnected)
            PopOutMonitorButton(navigationState: navigationState, enabled: viewModel.isConnected)
        }
    }

    // Help

    @CommandsBuilder
    private var helpCommands: some Commands {
        CommandGroup(replacing: .help) {
            OpenHelpButton()

            Divider()

            if let specURL = URL(string: "https://opcfoundation.org/developer-tools/specifications-unified-architecture") {
                Link(String(localized: "menu.help.opcSpec"), destination: specURL)
            }
            if let docURL = URL(string: "https://open62541.org/doc/current/") {
                Link(String(localized: "menu.help.open62541"), destination: docURL)
            }
        }
    }
}

// Help menu button

/// Opens the dedicated Help window. Lives in a View so it can read the
/// `openWindow` environment action (not available on the App type itself).
private struct OpenHelpButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("iOPCPlayer Help") {
            openWindow(id: WindowID.help)
        }
        .keyboardShortcut("?", modifiers: [.command])
    }
}

/// Application menu ▸ About iOPCPlayer: the app's own About window.
private struct AboutMenuButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(String(localized: "About iOPCPlayer")) {
            openWindow(id: WindowID.about)
        }
    }
}

// Window menu button

/// Command acting on the main window: fronts (or reopens) it first when
/// another window is key, so the change or sheet appears where the user
/// can see it.
private struct MainWindowCommand: View {
    let title: String
    var key: KeyEquivalent? = nil
    var modifiers: EventModifiers = .command
    let action: () -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let button = Button(title) {
            if !MainWindow.isKey { MainWindow.show(using: openWindow) }
            action()
        }
        if let key {
            button.keyboardShortcut(key, modifiers: modifiers)
        } else {
            button
        }
    }
}

/// ⇧⌘D duplicates in the NodeSet editors: the menu gives the key up there,
/// so the result never depends on key-equivalent routing.
enum DataPointsShortcut {
    /// Tabs whose editor uses ⇧⌘D for Duplicate.
    static let editorTabs: Set<NavigationTab> = [.nodeSetEditor, .professionalEditor]

    /// The Professional Editor's own window, or an editor tab of the main window.
    static func editorOwnsKey(selectedTab: NavigationTab, keyWindowID: String?) -> Bool {
        editorTabs.contains(selectedTab) || KeyWindowObserver.isWindow(keyWindowID, ofScene: WindowID.nodeSetEditor)
    }
}

/// Window ▸ Data Points (⇧⌘D unless an editor duplicates with it).
private struct DataPointsWindowButton: View {
    let navigationState: NavigationState
    let enabled: Bool
    private var keyWindow: KeyWindowObserver { .shared }

    var body: some View {
        let editorOwnsKey = DataPointsShortcut.editorOwnsKey(selectedTab: navigationState.selectedTab,
                                                             keyWindowID: keyWindow.keyWindowID)
        OpenWindowButton(title: String(localized: "Data Points"), id: WindowID.dataPointExplorer,
                         key: editorOwnsKey ? nil : "d", enabled: enabled)
    }
}

/// ⌘F: Find Node in the main window, or the Data Monitor's search field
/// while the monitor is the active content (its tab in the main window, or
/// its own window, which is not fronted away). The other windows
/// (Professional Editor, Methods, Help) keep ⌘F for their own search field.
private struct FindNodeCommand: View {
    let viewModel: MainViewModel
    let navigationState: NavigationState
    @FocusedValue(\.isMainScene) private var isMainScene
    private var keyWindow: KeyWindowObserver { .shared }

    var body: some View {
        let target = FindCommandTarget.resolve(mainWindowIsKey: isMainScene == true,
                                               monitorWindowIsKey: keyWindow.isMonitorWindowKey,
                                               selectedTab: navigationState.selectedTab,
                                               monitorPoppedOut: navigationState.isMonitorPoppedOut,
                                               connected: viewModel.isConnected)
        Button(String(localized: "menu.edit.findNode")) {
            switch target {
            case .monitorSearch: MonitorSearchField.requestFocus()
            case .globalSearch: navigationState.presentSheet(.globalSearch)
            case nil: break
            }
        }
        .keyboardShortcut("f", modifiers: [.command])
        .disabled(target == nil)
    }
}

/// Connection ▸ Read-Only Mode of the shown connection. Turning it off on a
/// live session asks first.
private struct ReadOnlyModeCommand: View {
    let viewModel: MainViewModel
    let pool: ConnectionPool

    var body: some View {
        Toggle(String(localized: "Read-Only Mode"), isOn: Binding(
            get: { viewModel.isReadOnly },
            set: { ReadOnlyMode.set($0, for: viewModel, pool: pool) }))
    }
}

/// Subscription ▸ Pause/Resume Publishing. The state comes from the
/// subscriptions themselves (a restored subscription keeps its mode), not
/// from a separate flag; a view of its own because `subscriptions` changes
/// with every data batch.
private struct PausePublishingCommand: View {
    let viewModel: MainViewModel
    let navigationState: NavigationState

    var body: some View {
        Button(viewModel.isPublishingPaused
               ? String(localized: "menu.subscription.resume")
               : String(localized: "menu.subscription.pause")) {
            let pause = !viewModel.isPublishingPaused
            navigationState.publishingPaused = pause
            Task {
                let succeeded = await viewModel.setPublishingMode(enabled: !pause)
                if !succeeded { navigationState.publishingPaused = viewModel.isPublishingPaused }
            }
        }
        .keyboardShortcut("p", modifiers: [.command, .shift])
        .disabled(!viewModel.isConnected || viewModel.subscriptionCount == 0)
    }
}

/// Subscription ▸ Clear Events with the same question as the Events tab's
/// trash button (the alarm list goes too). A view of its own, so event
/// traffic only refreshes this item, not every menu.
private struct ClearEventsCommand: View {
    let viewModel: MainViewModel

    var body: some View {
        Button(String(localized: "menu.subscription.clearEvents")) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Clear all events and alarm states?")
            alert.informativeText = String(localized: "The event log and the alarm list are emptied. Use Refresh Conditions to request the current alarm states again; recorded sessions stay unchanged.")
            alert.addButton(withTitle: String(localized: "Clear"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            viewModel.clearEvents()
        }
        .disabled(viewModel.events.isEmpty && viewModel.subscriptionViewModel.conditionStates.isEmpty)
    }
}

/// Reopens the main window from the Window menu, or fronts the existing one.
private struct ShowMainWindowButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(String(localized: "menu.window.main")) {
            MainWindow.show(using: openWindow)
        }
        .keyboardShortcut("0", modifiers: [.command])
    }
}

/// Start/stop of the built-in simulation server (with the editor's model
/// when the server holds none yet).
private struct SimulationServerCommand: View {
    let viewModel: MainViewModel

    var body: some View {
        let simulation = SimulationServerService.shared
        if simulation.isRunning {
            Button(String(localized: "Stop Simulation Server")) {
                Task { await simulation.stop() }
            }
            .keyboardShortcut("s", modifiers: [.command, .option, .control])
            .disabled(simulation.isBusy)
        } else {
            Button(String(localized: "Start Simulation Server")) {
                let model = viewModel.activeEditableNodeSet
                let name = viewModel.activeNodeSetName
                Task { await simulation.startLoadingIfNeeded(model, name: name) }
            }
            .keyboardShortcut("s", modifiers: [.command, .option, .control])
            .disabled(simulation.isBusy || simulation.startBlocker != nil)
        }
    }
}

// Auxiliary windows

enum WindowID {
    static let monitor = "data-monitor"
    static let methodExplorer = "method-explorer"
    static let dataPointExplorer = "datapoint-explorer"
    static let stressTest = "stress-test"
    static let performanceTest = "performance-test"
    static let help = "help-window"
    static let about = "about"
    static let nodeSetEditor = "nodeset-editor"
}

/// Server entry in Connection ▸ Servers (checkmark on the active one).
private struct ServerMenuItem: View {
    let title: String
    let connection: ServerConnection
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        let viewModel = connection.viewModel
        let state = viewModel.isReconnecting
            ? ReconnectText.attempt(viewModel.reconnectAttempts)
            : AttentionRules.reconnectStopped(viewModel) ? ReconnectText.stopped : viewModel.connectionState.displayName
        Toggle(isOn: Binding(get: { isActive }, set: { _ in action() })) {
            Text(verbatim: "\(ServerNaming.withHost(title, hostLabel: MainViewModel.hostLabel(for: viewModel.serverUrl))) · \(state)")
        }
    }
}

/// Opens (or fronts) an auxiliary window from the Window menu.
private struct OpenWindowButton: View {
    let title: String
    let id: String
    let key: KeyEquivalent?
    var modifiers: EventModifiers = [.command, .shift]
    let enabled: Bool
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let key {
            Button(title) { openWindow(id: id) }
                .keyboardShortcut(key, modifiers: modifiers)
                .disabled(!enabled)
        } else {
            Button(title) { openWindow(id: id) }
                .disabled(!enabled)
        }
    }
}

/// Moves the Data Monitor into its own window (or fronts it).
private struct PopOutMonitorButton: View {
    // Commands don't inherit scene environment objects; passed explicitly.
    let navigationState: NavigationState
    let enabled: Bool
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(String(localized: "Data Monitor in Separate Window")) {
            navigationState.isMonitorPoppedOut = true
            openWindow(id: WindowID.monitor)
        }
        .keyboardShortcut("o", modifiers: [.command, .shift])
        .disabled(!enabled)
    }
}

// File dialogs

@MainActor
private func pickFileToOpen(types: [UTType]) async -> URL? {
    await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
        let panel = NSOpenPanel()
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        let response = panel.runModal()
        cont.resume(returning: response == .OK ? panel.url : nil)
    }
}

@MainActor
private func pickFolderToSave() async -> URL? {
    await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        let response = panel.runModal()
        cont.resume(returning: response == .OK ? panel.url : nil)
    }
}

// App delegate

/// Owns the connections, reopens the main window from the Dock, routes
/// notification clicks and quits in order: unsaved NodeSets and running
/// tests ask first, then every session is closed on its server (with a
/// timeout) and open recordings are ended.
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let navigationState: NavigationState
    let pool: ConnectionPool
    private var notifier: AppNotifier?
    private var isTerminating = false

    /// Whole quit cleanup; the network part gets most of it.
    static let disconnectTimeout: Duration = .seconds(3)
    static let recordingCloseTimeout: Duration = .seconds(1)

    override init() {
        let navigationState = NavigationState()
        let pool = ConnectionPool()
        pool.attach(navigationState: navigationState)
        self.navigationState = navigationState
        self.pool = pool
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // One main window: no tab bar with a "+" that would open a second one.
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Toasts are app-wide from the start (also legacy NotificationCenter posts).
        _ = ToastManager.shared
        UNUserNotificationCenter.current().delegate = self
        let notifier = AppNotifier(pool: pool, navigationState: navigationState)
        notifier.start()
        self.notifier = notifier
        // Automatic per-server workspaces; the last session if Settings ask for it.
        WorkspaceStore.shared.attach(pool: pool, navigationState: navigationState)
        WorkspaceStore.shared.restoreLastSessionIfEnabled()

        // NodeSet files opened or saved through the menus count for File ▸ Open Recent.
        let editor = pool.activeViewModel.nodeSetEditorVM
        editor.recordsRecentDocuments = true
        // A recovery copy from a session that ended unexpectedly: the editor
        // offers it as soon as it appears.
        if ProfessionalNodeSetEditorViewModel.hasRecoverableAutosave {
            navigationState.selectedTab = .professionalEditor
        }

        // Settings ▸ Connection: the last server's profile in the connection
        // dialog (the user confirms, so trust prompts and credentials apply).
        // Not next to a recovery copy, which asks first.
        // The last-session banner already offers that server (with its items):
        // a second dialog for it would compete with the banner's connect.
        if UserDefaults.standard.bool(forKey: ConnectionActions.connectLastServerAtLaunchKey),
           !ProfessionalNodeSetEditorViewModel.hasRecoverableAutosave,
           let profile = ConnectionActions.lastProfile(),
           !(WorkspaceStore.shared.launchSession?.servers.contains {
               $0.key == ConnectionProfile.normalizedURL(profile.url)
           } ?? false) {
            let pool = pool, navigationState = navigationState
            // Optional: connect without the user's confirmation when the
            // profile needs no input (the dialog checks it).
            let autoConnect = UserDefaults.standard.bool(forKey: ConnectionActions.connectAutomaticallyAtLaunchKey)
            // Next turn: the main window hosts the sheet once it is up.
            Task { @MainActor in
                ConnectionActions.openLastServer(profile, pool: pool, navigationState: navigationState,
                                                 autoConnect: autoConnect)
            }
        }

        // Opening the history database closes sessions a crash left open and
        // starts the retention schedule.
        Task { _ = await DatabaseManager.shared.getDatabaseStats(includeCounts: false) }

        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.notifier?.preferencesChanged() }
        }
        watchErrors()
    }

    /// Finder double-click or Open With on a `.iopcworkspace` file.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.pathExtension.lowercased() == WorkspaceFormat.fileExtension {
            WorkspaceFileActions.open(url)
        }
    }

    /// Dock click without visible windows: the main window, not whichever
    /// hidden auxiliary window happens to be first.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        // false: handled here; true lets SwiftUI open its default window.
        return !MainWindow.show()
    }

    // Quit

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A second ⌘Q while closing: the first one replies.
        if isTerminating { return .terminateLater }
        // The test question first: it has no side effects. The NodeSet guard
        // is the last question that can cancel: it removes the Professional
        // Editor's recovery copy only after both editors allow quitting, when
        // nothing below can stop the quit any more. Asking about the tests
        // afterwards could cancel a quit whose recovery copy is already gone.
        guard confirmQuitWhileTestsRun() else { return .terminateCancel }
        let editor = pool.activeViewModel
        guard NodeSetDocumentGuard.terminationReply(professional: editor.nodeSetEditorVM,
                                                    classic: editor.classicNodeSetVM) != .terminateCancel else {
            return .terminateCancel
        }
        // Before the sessions close: their workspaces and the session list.
        WorkspaceStore.shared.saveForQuit()
        let needsDisconnect = pool.connections.contains {
            $0.viewModel.opcuaService.hasClient || $0.viewModel.connectionState == .connecting
        }
        guard needsDisconnect else { return .terminateNow }
        isTerminating = true
        let pool = pool
        Task {
            await Self.closeEverything(pool: pool)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Long-run monitors and stress tests lose their run on quit.
    private func confirmQuitWhileTestsRun() -> Bool {
        let center = PerformanceTestCenter.shared
        let running = center.runningModels(in: pool).count + (center.stressTest.isRunning ? 1 : 0)
        guard running > 0 else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Quit while \(running) tests are running?")
        alert.informativeText = String(localized: "Running performance and stress tests stop. Their results so far are saved in the report.")
        alert.addButton(withTitle: String(localized: "Quit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// CloseSession for every connection (in parallel, also reconnecting
    /// ones), then any recording session still open is ended locally.
    static func closeEverything(pool: ConnectionPool) async {
        await runWithTimeout(disconnectTimeout) { await pool.disconnectAll() }
        await runWithTimeout(recordingCloseTimeout) {
            let database = DatabaseManager.shared
            for id in await database.activeSessionIds {
                await database.endSession(id, reason: .ended)
            }
        }
    }

    /// Runs `work` and returns when it finished or `timeout` passed,
    /// whichever comes first (true = finished). The work keeps running in
    /// the background after a timeout; quitting ends it.
    @discardableResult
    static func runWithTimeout(_ timeout: Duration, _ work: @escaping @MainActor () async -> Void) async -> Bool {
        let gate = CompletionGate()
        return await withCheckedContinuation { continuation in
            gate.continuation = continuation
            Task { @MainActor in
                await work()
                gate.finish(true)
            }
            Task { @MainActor in
                try? await Task.sleep(for: timeout)
                gate.finish(false)
            }
        }
    }

    /// Resumes its continuation once (work or timeout, whichever first).
    @MainActor
    private final class CompletionGate {
        var continuation: CheckedContinuation<Bool, Never>?

        func finish(_ value: Bool) {
            continuation?.resume(returning: value)
            continuation = nil
        }
    }

    // Errors while the main window is closed

    /// The error alert lives in the main window; without it the message
    /// becomes a toast in the key window when that one shows toasts.
    /// Otherwise it stays pending and the main window's alert shows it once
    /// the window opens, so an error is never dropped unseen.
    private func watchErrors() {
        let (viewModel, toastHostIsKey) = withObservationTracking {
            let viewModel = pool.activeViewModel
            _ = viewModel.showError
            // Re-checked when a toast-hosting window becomes key (app back in front).
            return (viewModel, ToastWindowTracker.shared.keyHostCount > 0)
        } onChange: { [weak self] in
            Task { @MainActor in self?.watchErrors() }
        }
        guard viewModel.showError, !MainWindow.isVisible, toastHostIsKey, NSApp.isActive else { return }
        let message = viewModel.errorMessage ?? String(localized: "An unknown error occurred")
        ToastManager.shared.error(ServerNaming.displayName(for: viewModel, in: pool), message: message)
        viewModel.dismissError()
    }

    // Notifications

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let connection = info[AppNotifier.connectionKey] as? String
        let kind = info[AppNotifier.kindKey] as? String
        await MainActor.run { notifier?.handleResponse(connectionId: connection, kind: kind) }
    }

    /// In front, toasts and the sidebar already tell; the notification goes
    /// to Notification Center only.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let active = await MainActor.run { NSApp.isActive }
        return active ? [.list] : [.banner, .list, .sound]
    }
}
