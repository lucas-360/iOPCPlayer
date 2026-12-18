//
//  ConnectionActions.swift
//  OPC_player
//
//  Disconnect, close and reconnect with the same confirmation everywhere
//  (menu, sidebar, status bar, server info)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import AppKit

/// User-facing connection commands. Disconnecting drops subscriptions,
/// monitored items, the event monitor and ends the recording session, so
/// it asks first when there is something to lose ("Don't ask again" opts out).
@MainActor
enum ConnectionActions {
    nonisolated static let skipConfirmationKey = "connection.skipDisconnectConfirmation"
    /// Settings ▸ Connection: open the last server's profile in the
    /// connection dialog at launch (off by default).
    nonisolated static let connectLastServerAtLaunchKey = "connection.connectLastServerAtLaunch"
    /// Settings ▸ Connection: with the key above, connect at launch without
    /// waiting for the user when the profile needs no input (off by default).
    nonisolated static let connectAutomaticallyAtLaunchKey = "connection.connectLastServerAutomatically"

    /// What a disconnect would end; nil when nothing is lost.
    nonisolated static func lossSummary(subscriptions: Int, monitoredItems: Int, eventMonitor: Bool,
                                        recording: Bool) -> String? {
        var parts: [String] = []
        if monitoredItems > 0 {
            parts.append(String(localized: "\(monitoredItems) monitored items in \(subscriptions) subscriptions"))
        } else if subscriptions > 0 {
            parts.append(String(localized: "\(subscriptions) subscriptions"))
        }
        if eventMonitor { parts.append(String(localized: "the event monitor")) }
        if recording { parts.append(String(localized: "the history recording")) }
        guard !parts.isEmpty else { return nil }
        return parts.formatted(.list(type: .and))
    }

    static func lossSummary(for viewModel: MainViewModel) -> String? {
        let service = viewModel.opcuaService
        guard service.hasClient || viewModel.connectionState == .connecting else { return nil }
        return lossSummary(subscriptions: viewModel.subscriptionCount,
                           monitoredItems: viewModel.monitoredItemCount,
                           eventMonitor: viewModel.subscriptionViewModel.eventMonitor != nil,
                           recording: viewModel.persistToDatabase && viewModel.isConnected)
    }

    /// True when the user agrees (or nothing would be lost).
    static func confirm(disconnecting viewModel: MainViewModel, closing: Bool, name: String) -> Bool {
        guard !UserDefaults.standard.bool(forKey: skipConfirmationKey),
              let summary = lossSummary(for: viewModel) else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = closing
            ? String(localized: "Close the connection to \(name)?")
            : String(localized: "Disconnect from \(name)?")
        alert.informativeText = String(localized: "This ends \(summary). Reconnect (⌥⌘R) keeps them instead.")
        alert.addButton(withTitle: closing ? String(localized: "Close Connection") : String(localized: "Disconnect"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Don't ask again")
        let confirmed = alert.runModal() == .alertFirstButtonReturn
        if confirmed, alert.suppressionButton?.state == .on {
            UserDefaults.standard.set(true, forKey: skipConfirmationKey)
        }
        return confirmed
    }

    /// Disconnect after confirmation. A new session starts unpaused. The
    /// returned task lets callers await the teardown; nil when cancelled.
    @discardableResult
    static func disconnect(_ viewModel: MainViewModel, pool: ConnectionPool?,
                           navigationState: NavigationState?) -> Task<Void, Never>? {
        let name = ServerNaming.displayName(for: viewModel, in: pool)
        guard confirm(disconnecting: viewModel, closing: false, name: name) else { return nil }
        if pool == nil || pool?.activeViewModel === viewModel { navigationState?.publishingPaused = false }
        return Task { await viewModel.disconnect() }
    }

    /// Disconnect and remove a connection after confirmation.
    static func close(_ id: UUID, pool: ConnectionPool, navigationState: NavigationState) {
        guard let connection = pool.connections.first(where: { $0.id == id }) else { return }
        let name = ServerNaming.displayName(for: connection.viewModel, in: pool)
        guard confirm(disconnecting: connection.viewModel, closing: true, name: name) else { return }
        Task { await pool.close(id, navigationState: navigationState) }
    }

    /// Reconnect keeping the workspace; while the automatic reconnect waits
    /// this is "Retry Now". With `navigationState`, a secure reconnect that
    /// stopped on a certificate check opens the connection dialog instead
    /// (`retryOpensConnectionDialog`): the server may present a renewed
    /// certificate, and retrying with the old trust list would fail forever.
    static func reconnect(_ viewModel: MainViewModel, pool: ConnectionPool? = nil,
                          navigationState: NavigationState? = nil) {
        if let navigationState, opensConnectionDialog(for: viewModel, pool: pool) {
            if let pool, let id = pool.connections.first(where: { $0.viewModel === viewModel })?.id,
               id != pool.activeID {
                pool.activate(id, navigationState: navigationState)
            }
            navigationState.presentSheet(.connection)
        } else if viewModel.isReconnecting || viewModel.isReconnectStopped {
            viewModel.retryReconnectNow()
        } else {
            Task { await viewModel.reconnect() }
        }
    }

    /// The dialog configures the visible connection (or one added in the
    /// background, which has no reconnect to check), so it opens only when
    /// it will show `viewModel`.
    private static func opensConnectionDialog(for viewModel: MainViewModel, pool: ConnectionPool?) -> Bool {
        guard ConnectionTrust.retryOpensConnectionDialog(reconnectStopped: viewModel.isReconnectStopped,
                                                         reverse: viewModel.opcuaService.reverseParameters != nil,
                                                         mode: viewModel.configuration.securityMode,
                                                         reconnectError: viewModel.lastReconnectError) else { return false }
        guard let pool else { return true }
        return pool.pendingConnection == nil && pool.connections.contains { $0.viewModel === viewModel }
    }

    /// The server of the newest connection profile (Recent Servers).
    static func lastProfile(from defaults: UserDefaults = .standard) -> ConnectionProfile? {
        ConnectionProfileStore.load(from: defaults).first
    }

    /// "Connect to <last server>": the dialog loads the whole profile
    /// (security, user, a remembered Keychain password) and connects on the
    /// user's confirmation, so trust prompts and credentials are never skipped.
    /// With `autoConnect` it connects by itself when the profile needs no
    /// input (`connectsWithoutInput`).
    static func openLastServer(_ profile: ConnectionProfile, pool: ConnectionPool, navigationState: NavigationState,
                               autoConnect: Bool = false) {
        pool.openRecentServer(profile.url, profileID: profile.id, asAdditionalConnection: false,
                              navigationState: navigationState, autoConnect: autoConnect)
    }

    /// The profile connects without any input: dialled directly (not a
    /// reverse wait), anonymous or with a password remembered in the
    /// Keychain, and either without security or with a server certificate
    /// that was trusted before and is still valid.
    static func connectsWithoutInput(_ profile: ConnectionProfile, hasStoredPassword: Bool,
                                     hasTrustedCertificate: Bool) -> Bool {
        guard profile.reversePort == nil else { return false }
        switch profile.authType ?? .anonymous {
        case .anonymous:
            break
        case .userPassword:
            guard profile.rememberPassword, hasStoredPassword, !(profile.username ?? "").isEmpty else { return false }
        case .certificate:
            return false
        }
        return profile.securityMode == OPCUAEndpoint.SecurityMode.none || hasTrustedCertificate
    }

    // Saved credentials of removed servers

    /// A password in the Keychain, keyed like the connection dialog stores
    /// it: the server's normalized URL and the user name.
    nonisolated struct SavedLogin: Hashable, Sendable {
        let key: String
        let username: String
    }

    /// What happens to the Keychain password when a server is removed from
    /// Recent Servers.
    enum PasswordCleanup: Equatable {
        /// No user name, so no password was saved.
        case none
        /// Nobody else uses it: delete it with the entry.
        case delete(SavedLogin)
        /// Other entries of the same server and user still read it: ask.
        case ask(SavedLogin, sharedWith: [ConnectionProfile])
    }

    /// Removing an entry must not leave its password behind: the dialog
    /// would quietly use it again when someone later types the same server
    /// and user. `remaining` is the list without `profile`.
    nonisolated static func passwordCleanup(removing profile: ConnectionProfile,
                                            remaining: [ConnectionProfile]) -> PasswordCleanup {
        guard let user = profile.username, !user.isEmpty else { return .none }
        let login = SavedLogin(key: profile.key, username: user)
        let sharing = remaining.filter { $0.id != profile.id && $0.key == login.key && $0.username == user }
        // Without "Remember password" on any of them the Keychain holds
        // nothing to ask about; deleting quietly also clears a leftover.
        guard !sharing.isEmpty, profile.rememberPassword || sharing.contains(where: \.rememberPassword) else {
            return .delete(login)
        }
        return .ask(login, sharedWith: sharing)
    }

    /// True when the user also wants the password shared with `others` gone.
    /// Keeping it is the default: the other entries still need it.
    static func confirmDeletingSharedPassword(username: String, sharedWith others: [ConnectionProfile]) -> Bool {
        let names = others.map(\.displayName).formatted(.list(type: .and))
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Also delete the saved password?")
        alert.informativeText = String(localized: "The password of \(username) saved in the Keychain is also used by \(names).")
        alert.addButton(withTitle: String(localized: "Keep Password"))
        let delete = alert.addButton(withTitle: String(localized: "Delete Password"))
        delete.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Deletes what the Keychain holds for `profiles`: the passwords (under
    /// the normalized and the raw URL, both are read) and, with
    /// `certificateFiles`, the remembered client certificate and key files.
    /// Blocking SecItem calls: run it off the main thread.
    nonisolated static func deleteSavedCredentials(of profiles: [ConnectionProfile], passwords: Bool = true,
                                                   certificateFiles: Bool, keychain: KeychainService = .shared) {
        for profile in profiles {
            if passwords, let user = profile.username, !user.isEmpty {
                try? keychain.deletePassword(for: profile.key, username: user)
                try? keychain.deletePassword(for: profile.url, username: user)
            }
            guard certificateFiles else { continue }
            for kind in [ConnectionProfile.CertificateFileKind.certificate, .privateKey] {
                try? keychain.deleteCertificatePath(for: ConnectionProfile.certificateAccount(kind, url: profile.url))
                try? keychain.deleteCertificatePath(for: ConnectionProfile.legacyCertificateAccount(kind, url: profile.url))
            }
        }
    }

    /// File › Open Recent › Clear Menu: forgets the recent servers together
    /// with the passwords and certificate files saved for them, so nothing
    /// of a cleared server is used again without being entered anew.
    static func clearRecentServers(navigationState: NavigationState) {
        let profiles = ConnectionProfileStore.load(from: navigationState.defaults)
        navigationState.clearRecentConnections()
        guard !profiles.isEmpty else { return }
        Task.detached(priority: .utility) {
            deleteSavedCredentials(of: profiles, certificateFiles: true)
        }
    }

    /// Asks for an alias of the server at `url` (empty restores the server name).
    static func rename(_ viewModel: MainViewModel, pool: ConnectionPool?) {
        let url = viewModel.serverUrl
        guard !url.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Rename Server")
        alert.informativeText = String(localized: "Name shown for \(url) in the sidebar, menus and notifications. Leave empty to use the server's own name.")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = ServerAliasStore.shared.alias(for: url) ?? ""
        field.placeholderString = viewModel.connectionDisplayName
        field.setAccessibilityLabel(String(localized: "Server name"))
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Rename"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        ServerAliasStore.shared.setAlias(field.stringValue, for: url)
    }
}

/// Read-only mode of one connection (Connection ▸ Read-Only Mode, status
/// bar, sidebar). The service refuses Write, Call, A&C calls, node
/// management and HistoryUpdate while it is on, before anything is sent.
@MainActor
enum ReadOnlyMode {
    /// Allowing writes to a live session asks first; switching to read-only
    /// or changing it before connecting never does.
    nonisolated static func needsConfirmation(enabling: Bool, hasSession: Bool) -> Bool {
        !enabling && hasSession
    }

    static func hasSession(_ viewModel: MainViewModel) -> Bool {
        viewModel.isConnected || viewModel.isReconnecting || viewModel.isReconnectStopped
    }

    /// Switches the mode of `viewModel`; false when the user kept read-only.
    @discardableResult
    static func set(_ enabled: Bool, for viewModel: MainViewModel, pool: ConnectionPool?) -> Bool {
        guard viewModel.isReadOnly != enabled else { return true }
        if needsConfirmation(enabling: enabled, hasSession: hasSession(viewModel)) {
            let name = ServerNaming.displayName(for: viewModel, in: pool)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Allow writing to \(name)?")
            alert.informativeText = String(localized: "Writes, method calls, alarm acknowledgements, node management and history updates are sent to the server again.")
            alert.addButton(withTitle: String(localized: "Allow Writing"))
            alert.addButton(withTitle: String(localized: "Stay Read-Only"))
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
        }
        viewModel.isReadOnly = enabled
        return true
    }

    static func toggle(_ viewModel: MainViewModel, pool: ConnectionPool?) {
        set(!viewModel.isReadOnly, for: viewModel, pool: pool)
    }
}
