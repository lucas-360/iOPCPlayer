//
//  WorkspaceCommands.swift
//  OPC_player
//
//  File > Save Workspace… / Open Workspace…, item list import/export into
//  the Data Monitor, Window > All Servers Monitor, and the Settings section
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

extension WindowID {
    static let crossServerMonitor = "cross-server-monitor"
}

/// Menu commands of the workspace. They work on the pool directly, so they
/// also work while the main window is closed.
struct WorkspaceCommands: Commands {
    let pool: ConnectionPool
    let navigationState: NavigationState

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Divider()
            WorkspaceFileMenuItems(pool: pool)
        }
        CommandGroup(after: .windowArrangement) {
            CrossServerMonitorMenuItem()
        }
    }
}

/// Own view, so the enabled states follow the connections.
private struct WorkspaceFileMenuItems: View {
    let pool: ConnectionPool

    private var hasSession: Bool {
        pool.connections.contains { $0.viewModel.isConnected || $0.viewModel.opcuaService.hasClient }
    }

    var body: some View {
        Button(String(localized: "Save Workspace…")) {
            WorkspaceFileActions.saveWorkspace()
        }
        .disabled(!hasSession)

        Button(String(localized: "Open Workspace…")) {
            WorkspaceFileActions.openWorkspace()
        }

        Menu(String(localized: "Monitored Items")) {
            Button(String(localized: "Import into Data Monitor…")) {
                WorkspaceFileActions.importItems(into: pool.activeViewModel)
            }
            .disabled(!pool.activeViewModel.isConnected)

            Button(String(localized: "Export from Data Monitor…")) {
                WorkspaceFileActions.exportItems(of: pool.activeViewModel, pool: pool)
            }
            .disabled(pool.activeViewModel.monitoredItemCount == 0)
        }
    }
}

private struct CrossServerMonitorMenuItem: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(String(localized: "All Servers Monitor")) {
            openWindow(id: WindowID.crossServerMonitor)
        }
        .keyboardShortcut("a", modifiers: [.command, .option, .shift])
    }
}

/// Save and open panels (native panels, so the commands need no window).
@MainActor
enum WorkspaceFileActions {
    static func saveWorkspace() {
        guard let document = WorkspaceStore.shared.document() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [WorkspaceFormat.contentType]
        panel.nameFieldStringValue = String(localized: "Workspace") + "." + WorkspaceFormat.fileExtension
        panel.message = String(localized: "Saves the open servers with their subscriptions, monitored items and event monitors. Passwords are not saved.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try document.encoded().write(to: url, options: [.atomic])
            ToastManager.shared.success(String(localized: "Workspace Saved"),
                                        message: String(localized: "\(document.servers.count) servers, \(document.itemCount) items in \(url.lastPathComponent)"))
        } catch {
            ToastManager.shared.error(String(localized: "Workspace not saved"), message: error.localizedDescription)
        }
    }

    static func openWorkspace() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [WorkspaceFormat.contentType, .json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    static func open(_ url: URL) {
        do {
            let data = try Data(contentsOf: url)
            let document = try WorkspaceDocument.decode(data)
            guard !document.servers.isEmpty else {
                ToastManager.shared.warning(String(localized: "The workspace contains no servers"))
                return
            }
            // A file from elsewhere names arbitrary hosts: nothing is contacted
            // before the user has seen which ones.
            let servers = WorkspaceStore.shared.serversToContact(in: document)
            guard servers.isEmpty || confirmConnecting(to: servers, fileName: url.lastPathComponent) else { return }
            Task { await WorkspaceStore.shared.open(document) }
        } catch {
            ToastManager.shared.error(String(localized: "Could not open \(url.lastPathComponent)"),
                                      message: error.localizedDescription)
        }
    }

    /// Lists the servers the workspace connects to and asks before any
    /// connection is made.
    private static func confirmConnecting(to servers: [WorkspaceServer], fileName: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Open \(fileName) and connect?")
        alert.informativeText = serverListMessage(servers)
        alert.addButton(withTitle: String(localized: "Connect"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// The confirmation text: the count, up to ten servers and a hint.
    static func serverListMessage(_ servers: [WorkspaceServer], limit: Int = 10) -> String {
        var lines = servers.prefix(limit).map { server in
            let url = String(server.connection.url.prefix(200))
            guard let alias = server.connection.alias?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !alias.isEmpty else { return url }
            return "\(alias.prefix(80)) (\(url))"
        }
        if servers.count > limit { lines.append(String(localized: "… and \(servers.count - limit) more")) }
        return String(localized: "This workspace connects to \(servers.count) servers:") + "\n\n"
            + lines.joined(separator: "\n") + "\n\n"
            + String(localized: "Only open workspace files from sources you trust.")
    }

    static func importItems(into viewModel: MainViewModel) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = WorkspaceItemList.contentTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = String(localized: "A CSV or JSON list with one NodeId per item (nsu= or ns= form), optionally with name, sampling interval, queue size and filter.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await WorkspaceItemListFile.importFile(at: url, into: viewModel) }
    }

    static func exportItems(of viewModel: MainViewModel, pool: ConnectionPool) {
        let entries = WorkspaceStore.shared.itemList(of: viewModel)
        guard !entries.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText, .json]
        panel.allowsOtherFileTypes = false
        let name = ServerNaming.displayName(for: viewModel, in: pool)
        panel.nameFieldStringValue = String(localized: "Monitored Items \(name)") + ".csv"
        panel.message = String(localized: "CSV or JSON, depending on the file extension.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = url.pathExtension.lowercased() == "json"
                ? try WorkspaceItemList.json(entries)
                : Data(WorkspaceItemList.csv(entries).utf8)
            try data.write(to: url, options: [.atomic])
            ToastManager.shared.success(String(localized: "Items Exported"),
                                        message: String(localized: "\(entries.count) items in \(url.lastPathComponent)"))
        } catch {
            ToastManager.shared.error(String(localized: "Export Failed"), message: error.localizedDescription)
        }
    }
}

/// Settings > Connection > Workspace.
struct WorkspaceSettingsSection: View {
    @AppStorage(WorkspaceStore.autoRestoreKey) private var autoRestore = false
    @AppStorage(WorkspaceStore.restoreSessionAtLaunchKey) private var restoreSessionAtLaunch = false

    var body: some View {
        Section {
            Toggle("Restore a server's last workspace automatically", isOn: $autoRestore)
            Toggle("Restore the last session at launch", isOn: $restoreSessionAtLaunch)
        } header: {
            Text("Workspace")
        } footer: {
            Text("Subscriptions, monitored items, the event monitor and logged nodes are saved per server on this Mac when they change, on disconnect and on quit. After the next connect to that server iOPCPlayer offers to restore them, or restores them at once with the first option. The last session offers the servers that were open at quit; they connect when you confirm. Passwords stay in the Keychain.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
