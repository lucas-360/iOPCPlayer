//
//  MonitorWindowView.swift
//  OPC_player
//
//  Data Monitor hosted in its own window, plus pop-out/dock helpers
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct MonitorWindowView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(NavigationState.self) private var navigationState
    @Environment(ConnectionPool.self) private var pool

    /// Reconnecting, or the automatic reconnect stopped with the client kept.
    private var isInterrupted: Bool {
        viewModel.isReconnecting || AttentionRules.reconnectStopped(viewModel)
    }

    var body: some View {
        // One container that lives as long as the window: the appear and
        // disappear handlers run for the window only, not when the server
        // shown changes or the content switches on (dis)connect.
        VStack(spacing: 0) {
            if isInterrupted {
                ReconnectBanner()
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            ZStack {
                // A dropped connection keeps the last values on screen (marked
                // stale) instead of swapping in the empty "Not Connected" state.
                if viewModel.isConnected || isInterrupted || viewModel.monitorStore.isRestoring
                    || !viewModel.monitorStore.currentItems.isEmpty {
                    // Selection and search are swapped per connection by the
                    // pool, trends and pause live in the connection's store;
                    // sheets and dialogs of one server must not carry over.
                    // The pool id, not the model's address: a freed model's
                    // address can be reused by the next connection.
                    EnhancedDataMonitorView(placement: .window)
                        .id(pool.activeID)
                } else {
                    EmptyStateView(icon: "bolt.slash", title: "Not Connected",
                                   message: "Connect to a server to monitor data.")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(DesignTokens.Animation.fast, value: isInterrupted)
        .withToasts()
        .onAppear { MonitorWindowLifecycle.appeared(navigationState) }
        // Closing the window docks the monitor back into the main window.
        .onDisappear { MonitorWindowLifecycle.disappeared(navigationState) }
    }
}

/// Counts the monitor window's root views, so `isMonitorPoppedOut` stays
/// true while one is on screen, whatever order SwiftUI runs a replaced
/// view's onAppear and the old one's onDisappear in.
@MainActor
enum MonitorWindowLifecycle {
    private(set) static var visibleRoots = 0

    static func appeared(_ navigationState: NavigationState) {
        visibleRoots += 1
        navigationState.isMonitorPoppedOut = true
    }

    static func disappeared(_ navigationState: NavigationState) {
        visibleRoots = max(visibleRoots - 1, 0)
        if visibleRoots == 0 { navigationState.isMonitorPoppedOut = false }
    }
}

/// Moving the Data Monitor between the main window and its own window.
enum MonitorWindowDocking {
    static func popOut(_ navigationState: NavigationState, openWindow: OpenWindowAction) {
        navigationState.isMonitorPoppedOut = true
        openWindow(id: WindowID.monitor)
    }

    static func moveBack(_ navigationState: NavigationState, openWindow: OpenWindowAction,
                         dismissWindow: DismissWindowAction) {
        navigationState.isMonitorPoppedOut = false
        navigationState.selectedTab = .monitor
        // Front (or reopen) the main window; otherwise no window may be left.
        MainWindow.show(using: openWindow)
        dismissWindow(id: WindowID.monitor)
    }
}

/// Shown in the main window's Data Monitor tab while the monitor is popped out.
struct MonitorPoppedOutPlaceholder: View {
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        ContentUnavailableView {
            Label("Data Monitor Is in a Separate Window", systemImage: "macwindow.on.rectangle")
        } description: {
            Text("The live Data Monitor is shown in its own window. Drag nodes from the Node Browser into that window to monitor them.")
        } actions: {
            Button("Move Back to Main Window") {
                MonitorWindowDocking.moveBack(navigationState, openWindow: openWindow, dismissWindow: dismissWindow)
            }
            .buttonStyle(.borderedProminent)

            Button("Show Monitor Window") {
                openWindow(id: WindowID.monitor)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Shown in the side panel while the monitor is in its own window.
struct MonitorPanelPoppedOutPlaceholder: View {
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        ContentUnavailableView {
            Label("Data Monitor Is in a Separate Window", systemImage: "macwindow.on.rectangle")
        } description: {
            Text("Show it here instead, or bring its window to the front.")
        } actions: {
            Button("Show in Panel") {
                navigationState.isMonitorPoppedOut = false
                dismissWindow(id: WindowID.monitor)
            }
            .buttonStyle(.borderedProminent)

            Button("Show Monitor Window") {
                openWindow(id: WindowID.monitor)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
