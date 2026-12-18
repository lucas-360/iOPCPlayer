//
//  BrowserMenus.swift
//  OPC_player
//
//  Menus shared by the address bar and the node browser (favorites,
//  history, recent nodes, quick navigation) and node copy/export helpers
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

// Copy helpers

enum NodeClipboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// `nsu=<uri>;…` form (stable across namespace table changes).
    @MainActor
    static func expandedId(_ nodeId: OPCUANodeId, in viewModel: MainViewModel) -> String {
        nodeId.expandedString(namespaces: viewModel.namespaceArray)
    }

    /// Tab-separated rows for spreadsheets: NodeId, nsu= form, DisplayName,
    /// BrowsePath, NodeClass (header first).
    @MainActor
    static func tsv(_ nodes: [BrowseTreeNode], in viewModel: MainViewModel) -> String {
        let header = ["NodeId", "ExpandedNodeId", "DisplayName", "BrowsePath", "NodeClass"].joined(separator: "\t")
        let rows = nodes.map { node in
            [node.nodeId.toString(), expandedId(node.nodeId, in: viewModel), node.displayName,
             BrowsePathText.text(for: node), node.nodeClass.displayName]
                .map(sanitized)
                .joined(separator: "\t")
        }
        return ([header] + rows).joined(separator: "\n")
    }

    /// Tabs and line breaks would break the columns.
    static func sanitized(_ field: String) -> String {
        field.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
    }
}

// Favorites

/// Favorites of the connected server: navigate, remove single entries,
/// entries of other servers, export/import. The caller asks before
/// clearing all (`onClearAll`).
struct FavoritesMenuContent: View {
    let viewModel: MainViewModel
    let onClearAll: () -> Void

    private var favoritesVM: FavoritesViewModel { viewModel.favoritesVM }

    var body: some View {
        let favorites = favoritesVM.favorites
        let others = favoritesVM.otherServerFavorites
        if favorites.isEmpty {
            Text("No favorites for this server")
        } else {
            ForEach(favorites) { favorite in
                Button {
                    open(favorite)
                } label: {
                    Label {
                        Text(verbatim: favorite.path.isEmpty ? favorite.displayName
                             : "\(favorite.displayName)  (\(favorite.path))")
                    } icon: {
                        Image(systemName: favorite.nodeClass.iconName)
                    }
                }
            }
            Divider()
            Menu("Remove Favorite") {
                ForEach(favorites) { favorite in
                    Button {
                        favoritesVM.removeFavorite(favorite)
                    } label: {
                        Text(verbatim: favorite.displayName)
                    }
                }
            }
        }
        if !others.isEmpty {
            Menu("Other Servers (\(others.count))") {
                ForEach(others) { favorite in
                    Menu {
                        Button("Remove Favorite", role: .destructive) {
                            favoritesVM.removeFavorite(favorite)
                        }
                    } label: {
                        Text(verbatim: "\(favorite.displayName) · \(favorite.serverName ?? favorite.serverKey ?? String(localized: "Unknown server"))")
                    }
                }
            }
        }
        Divider()
        Button("Export Favorites…") { exportFavorites() }
            .disabled(favorites.isEmpty && others.isEmpty)
        Button("Import Favorites…") { importFavorites() }
        if !favorites.isEmpty {
            Divider()
            Button(role: .destructive, action: onClearAll) {
                Label("Clear All Favorites…", systemImage: "trash")
            }
            // Shared favorites from 1.x stay; with only those there is
            // nothing this command would remove.
            .disabled(favoritesVM.clearableFavorites.isEmpty)
        }
    }

    private func open(_ favorite: StoredFavorite) {
        guard let nodeId = favoritesVM.resolvedNodeId(of: favorite) else {
            ToastManager.postError(String(localized: "Favorite not available"),
                                   message: String(localized: "The namespace of “\(favorite.displayName)” does not exist on this server."))
            return
        }
        Task { await viewModel.browseVM.navigateToNode(nodeId) }
    }

    private func exportFavorites() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Favorites.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try favoritesVM.store.exportData().write(to: url, options: .atomic)
        } catch {
            ToastManager.postError(String(localized: "Export failed"), message: error.localizedDescription)
        }
    }

    private func importFavorites() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let added = try favoritesVM.store.importData(Data(contentsOf: url))
            favoritesVM.loadFavorites()
            ToastManager.postInfo(String(localized: "Favorites imported"),
                                  message: String(localized: "\(added) favorites added."))
        } catch {
            ToastManager.postError(String(localized: "Import failed"), message: error.localizedDescription)
        }
    }
}

/// Confirmation for "Clear All Favorites…", attached by the menu's owner.
struct ClearFavoritesConfirmation: ViewModifier {
    let viewModel: MainViewModel
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Delete all favorites of this server?",
            isPresented: $isPresented,
            titleVisibility: .visible
        ) {
            Button("Clear All Favorites", role: .destructive) {
                viewModel.clearAllFavorites()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            // Only this server's own entries are removed, not the shared 1.x ones.
            Text("\(viewModel.favoritesVM.clearableFavorites.count) favorites will be removed. This can't be undone.")
        }
    }
}

// History and recent nodes

struct HistoryMenuContent: View {
    let viewModel: MainViewModel

    var body: some View {
        if viewModel.browseHistory.isEmpty {
            Text("No history")
        } else {
            // suffix(15) starts at `base`, so entry `offset` maps to base + offset.
            let base = max(0, viewModel.browseHistory.count - 15)
            ForEach(Array(viewModel.browseHistory.suffix(15).enumerated().reversed()), id: \.offset) { offset, node in
                Button {
                    Task { await viewModel.goToHistory(at: base + offset) }
                } label: {
                    Label(node.displayName, systemImage: base + offset == viewModel.historyIndex
                          ? "checkmark" : node.nodeClass.iconName)
                }
            }
        }
    }
}

struct RecentNodesMenuContent: View {
    let viewModel: MainViewModel

    var body: some View {
        if viewModel.recentNodes.isEmpty {
            Text("No recent nodes")
        } else {
            ForEach(viewModel.recentNodes.prefix(15)) { node in
                Button {
                    Task { await viewModel.browseVM.navigateToNode(node.nodeId) }
                } label: {
                    Label(node.displayName, systemImage: node.nodeClass.iconName)
                }
            }
        }
    }
}

struct QuickNavigationMenuContent: View {
    let viewModel: MainViewModel

    var body: some View {
        item("Objects", "folder.fill", .objects)
        item("Types", "square.stack.3d.up.fill", .types)
        item("Views", "eye.fill", .views)
        Divider()
        item("Server", "server.rack", .server)
    }

    private func item(_ title: LocalizedStringKey, _ icon: String, _ nodeId: OPCUANodeId) -> some View {
        Button {
            Task { await viewModel.browseVM.navigateToNode(nodeId) }
        } label: {
            Label(title, systemImage: icon)
        }
    }
}

// Node actions shared by the tree, the search results and the references

/// Texts and actions of the browser's node menus.
@MainActor
enum BrowserNodeActions {
    /// ⌃⌘M: add the selection to the Data Monitor (⌥⌘M is Minimize All).
    static let addToMonitorShortcut = KeyboardShortcut("m", modifiers: [.command, .control])

    /// Why write, call and node management entries are off.
    static var readOnlyNote: String {
        String(localized: "Read-only connection: writing, method calls and node management are turned off.")
    }

    /// False when a read-only connection refuses calling `methodId` (the
    /// service's own list: ConditionRefresh, ConditionRefresh2, GetMonitoredItems).
    static func canCall(_ methodId: OPCUANodeId, readOnly: Bool) -> Bool {
        !readOnly || OPCUAService.isAllowedWhenReadOnly(methodId)
    }

    /// Opens the History tab with a Server History read of `nodes`.
    static func openServerHistory(_ nodes: [(nodeId: OPCUANodeId, name: String)],
                                  in navigationState: NavigationState) {
        guard !nodes.isEmpty else { return }
        navigationState.openHistory(NavigationState.HistoryRequest(
            nodeIds: nodes.map(\.nodeId), displayNames: nodes.map(\.name), source: .server))
    }

    /// Opens the Data Points window and scans the subtree below `nodeId`
    /// on `viewModel`'s connection.
    static func showDataPoints(below nodeId: OPCUANodeId, name: String, of viewModel: MainViewModel,
                               in pool: ConnectionPool?, openWindow: OpenWindowAction) {
        guard let pool else { return }
        let connection = pool.connections.first { $0.viewModel === viewModel } ?? pool.active
        let context = ExplorerStore.shared.context(for: connection, in: pool)
        openWindow(id: WindowID.dataPointExplorer)
        Task { await context.scan(below: nodeId, name: name, from: .dataPoints) }
    }

    /// "Use as Event Notifier": the node goes into the event monitor's draft
    /// and the Events tab opens, where Apply restarts the monitor. Changing
    /// a monitor writes nothing, so read-only connections allow it.
    static func useAsEventNotifier(_ nodeId: OPCUANodeId, name: String, of viewModel: MainViewModel,
                                   in navigationState: NavigationState) {
        let subscriptions = viewModel.subscriptionViewModel
        var draft = subscriptions.eventMonitorDraft
        draft.notifier = nodeId
        draft.notifierName = name.isEmpty ? nodeId.toString() : name
        subscriptions.eventMonitorDraft = draft
        navigationState.selectedTab = .events
    }

    /// The menu entry for an object whose EventNotifier was not read yet
    /// (it is only known for the selected node): reads it first, so an
    /// object that reports no events gets a hint instead of a monitor that
    /// never delivers anything. An unreadable attribute does not block it.
    static func useAsEventNotifierChecked(_ nodeId: OPCUANodeId, name: String, of viewModel: MainViewModel,
                                          in navigationState: NavigationState) async {
        let read = try? await viewModel.opcuaService.readAttribute(eventNotifierAttribute, of: nodeId)
        guard canNotifyEvents(nodeClass: .object, eventNotifier: read.flatMap(eventNotifier(from:))) else {
            let label = name.isEmpty ? nodeId.toString() : name
            ToastManager.postInfo(String(localized: "“\(label)” reports no events"),
                                  message: String(localized: "Its EventNotifier attribute does not allow subscribing to events. Choose the Server object or an object that reports events."))
            return
        }
        useAsEventNotifier(nodeId, name: name, of: viewModel, in: navigationState)
    }

    /// Attribute id of EventNotifier (Part 6, AttributeIds).
    static let eventNotifierAttribute: UInt32 = 12

    /// The EventNotifier byte of a read; nil when the read failed or the
    /// server sent something else.
    static func eventNotifier(from dataValue: OPCUADataValue) -> UInt8? {
        guard dataValue.isGood, !dataValue.value.isArray, case .byte(let bits) = dataValue.value.typedValue else {
            return nil
        }
        return bits
    }

    /// Objects carry the EventNotifier attribute; false when the read
    /// attribute says the node reports no events (bit 0, SubscribeToEvents).
    static func canNotifyEvents(nodeClass: OPCUANodeClass, eventNotifier: UInt8?) -> Bool {
        guard nodeClass == .object || nodeClass == .view else { return false }
        guard let eventNotifier else { return true }
        return eventNotifier & 0x01 != 0
    }

    /// Node classes whose subtree can hold data points.
    static func canScanBelow(_ nodeClass: OPCUANodeClass) -> Bool {
        nodeClass == .object || nodeClass == .view
    }

    static func subscriptionTitle(_ subscription: OPCUASubscription, isDefault: Bool) -> String {
        let interval = subscription.revisedPublishingInterval ?? subscription.publishingInterval
        let shown = "\(interval.formatted(.number.precision(.fractionLength(0...1)))) ms"
        return isDefault
            ? String(localized: "Subscription \(String(subscription.id)) (\(shown)), default")
            : String(localized: "Subscription \(String(subscription.id)) (\(shown))")
    }
}

/// "Add to Data Monitor" (the connection's default target) and, with more
/// than one subscription, "Add to Subscription" with each live one. Uses the
/// connection's own MonitorAddCoordinator (progress and confirmation).
struct AddToMonitorMenuItems: View {
    let viewModel: MainViewModel
    let nodes: [DraggableNodeInfo]
    /// Shows ⌃⌘M in the menu (the browser's hidden button handles the key).
    var showsShortcut = false

    var body: some View {
        Button {
            add(into: nil)
        } label: {
            Label("Add to Data Monitor", systemImage: "chart.line.uptrend.xyaxis")
        }
        .keyboardShortcut(showsShortcut ? BrowserNodeActions.addToMonitorShortcut : nil)

        // `subscriptionCount` only changes with the structure; the
        // subscription list itself republishes with every value.
        if viewModel.subscriptionCount > 1 {
            let defaultId = viewModel.opcuaService.defaultSubscriptionId
            Menu {
                ForEach(viewModel.opcuaService.subscriptions.filter { $0.lostReason == nil }) { subscription in
                    Button {
                        add(into: subscription.id)
                    } label: {
                        Text(verbatim: BrowserNodeActions.subscriptionTitle(
                            subscription, isDefault: subscription.id == defaultId))
                    }
                }
            } label: {
                Label("Add to Subscription", systemImage: "tray.and.arrow.down")
            }
        }
    }

    private func add(into subscriptionId: UInt32?) {
        guard !nodes.isEmpty else { return }
        MonitorAddCoordinator.coordinator(for: viewModel)
            .add(nodes, from: .browser, using: viewModel, into: subscriptionId)
    }
}
