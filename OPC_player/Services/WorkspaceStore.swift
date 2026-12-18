//
//  WorkspaceStore.swift
//  OPC_player
//
//  Automatic workspace per server (saved on changes, disconnect and quit,
//  offered after the next connect), the last session for the next launch,
//  and opening workspace files across the connection pool
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Combine
import CryptoKit
import Observation
import os.log

private let logger = Logger(subsystem: "com.LucasAapps.iOPCPlayer", category: "Workspace")

/// What to do once a connection is up (pure, for tests).
nonisolated enum WorkspaceRestoreDecision: Equatable, Sendable {
    /// Nothing saved, or the connection already has items.
    case nothing
    /// A workspace file or the last session asked for this server.
    case applyPending
    /// Settings: restore automatically.
    case restoreAutomatically
    /// Show the banner "Restore last workspace (N items)?".
    case offer
}

@MainActor
@Observable
final class WorkspaceStore {
    static let shared = WorkspaceStore()

    /// Settings: restore a server's last workspace without asking.
    nonisolated static let autoRestoreKey = "workspace.autoRestore"
    /// Settings: offer the servers and items of the last session at launch.
    nonisolated static let restoreSessionAtLaunchKey = "workspace.restoreSessionAtLaunch"
    /// Changes are written this long after the last one.
    nonisolated static let saveDelay: Duration = .seconds(2)

    /// A saved workspace waiting for the user's answer (one per connection).
    struct Offer: Identifiable, Equatable {
        let id: UUID
        let key: String
        let itemCount: Int
        let savedAt: Date
    }

    /// Open offers by connection id.
    private(set) var offers: [UUID: Offer] = [:]
    /// The last session, offered at launch until connected or dismissed.
    private(set) var launchSession: WorkspaceDocument?
    /// Servers of an opened workspace that wait for the connection dialog.
    private(set) var dialogQueue: [WorkspaceServer] = []

    /// Workspaces to apply once their server is connected (normalized URL).
    @ObservationIgnored private(set) var pendingApplies: [String: WorkspaceServer] = [:]
    /// The server whose connection dialog is open for a workspace.
    @ObservationIgnored private var presentedDialog: WorkspaceServer?
    /// Dialog connects still running after the sheet closed, by connection id:
    /// a failure drops their pending workspace.
    @ObservationIgnored private var dialogConnects: [UUID: WorkspaceServer] = [:]

    @ObservationIgnored let directory: URL
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored private weak var pool: ConnectionPool?
    @ObservationIgnored private weak var navigationState: NavigationState?
    @ObservationIgnored private var trackers: [UUID: Tracker] = [:]

    init(directory: URL = WorkspaceStore.defaultDirectory, defaults: UserDefaults = .standard) {
        self.directory = directory
        self.defaults = defaults
    }

    /// `<Application Support>/OPC_player/Workspaces`.
    nonisolated static var defaultDirectory: URL {
        URL.applicationSupportDirectory
            .appending(path: "OPC_player", directoryHint: .isDirectory)
            .appending(path: "Workspaces", directoryHint: .isDirectory)
    }

    var autoRestore: Bool { defaults.bool(forKey: Self.autoRestoreKey) }

    // Pure rules

    /// `continuesSession`: a manual reconnect whose session was decided
    /// already; the service brings that plan back itself, so nothing is
    /// offered or applied on top of it (that would create every item twice).
    nonisolated static func restoreDecision(hasPendingApply: Bool, planIsEmpty: Bool, savedItemCount: Int,
                                            autoRestore: Bool, continuesSession: Bool = false,
                                            isRestoring: Bool = false) -> WorkspaceRestoreDecision {
        if hasPendingApply { return .applyPending }
        if continuesSession || isRestoring { return .nothing }
        guard planIsEmpty, savedItemCount > 0 else { return .nothing }
        return autoRestore ? .restoreAutomatically : .offer
    }

    /// The plan may be saved: a settled session, not while the service
    /// restores or reconnects (its transient empty plan must never replace
    /// the saved one), not before the connect decision and not while a
    /// workspace is applied. While an offer waits, items the user creates
    /// meanwhile are saved; an empty plan never replaces the offered workspace
    /// (the capture merges it into the offer), and an item removed again
    /// must leave the saved state too.
    nonisolated static func mayCapture(isConnected: Bool, isRestoring: Bool, isReconnecting: Bool,
                                       decided: Bool, applying: Bool, offerPending: Bool = false) -> Bool {
        guard isConnected, !isRestoring, !isReconnecting, !applying else { return false }
        return decided || offerPending
    }

    /// What is saved while an offer waits: the offered workspace plus the
    /// items the user created meanwhile (nodes it holds already are left
    /// out), so neither the new items nor the offered ones are lost when the
    /// offer is never answered (disconnect, quit).
    nonisolated static func merging(_ offered: WorkspaceServer, with current: WorkspaceServer) -> WorkspaceServer {
        var merged = offered
        merged.connection = current.connection
        var seen = Set(offered.subscriptions.lazy.flatMap(\.items).map(\.nodeId))
        for subscription in current.subscriptions {
            var added = subscription
            added.items = subscription.items.filter { seen.insert($0.nodeId).inserted }
            if !added.items.isEmpty { merged.subscriptions.append(added) }
        }
        let logged = Set(offered.loggedNodes)
        merged.loggedNodes += current.loggedNodes.filter { !logged.contains($0) }
        if merged.eventMonitor == nil, let monitor = current.eventMonitor {
            // Its field keys refer to the namespace table it was taken with.
            merged.eventMonitor = monitor
            merged.namespaceUris = current.namespaceUris
        }
        // The offer names the time of its content: only own additions make
        // the saved workspace newer, a capture without them keeps the date.
        let addsContent = merged.subscriptions.count != offered.subscriptions.count
            || merged.loggedNodes.count != offered.loggedNodes.count
            || (offered.eventMonitor == nil && merged.eventMonitor != nil)
        merged.savedAt = addsContent ? current.savedAt : offered.savedAt
        return merged
    }

    // Files

    /// File of the automatic workspace of a server.
    func automaticFileURL(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "server-\(digest).json", directoryHint: .notDirectory)
    }

    var lastSessionURL: URL {
        directory.appending(path: "Last Session.json", directoryHint: .notDirectory)
    }

    /// The saved automatic workspace of a server, if any.
    func savedWorkspace(for key: String) -> WorkspaceServer? {
        guard let data = try? Data(contentsOf: automaticFileURL(for: key)),
              let document = try? WorkspaceDocument.decode(data) else { return nil }
        return document.servers.first { $0.key == key }
    }

    /// Writes (or, for an empty workspace, removes) a server's automatic workspace.
    func saveAutomatic(_ server: WorkspaceServer) {
        let url = automaticFileURL(for: server.key)
        guard !server.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        write(WorkspaceDocument(servers: [server], savedAt: server.savedAt), to: url)
    }

    func savedLastSession() -> WorkspaceDocument? {
        guard let data = try? Data(contentsOf: lastSessionURL) else { return nil }
        return try? WorkspaceDocument.decode(data)
    }

    /// Atomic and small (a few hundred KB for hundreds of items), so it runs
    /// in place: no write can overtake a newer one.
    private func write(_ document: WorkspaceDocument, to url: URL) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try document.encoded().write(to: url, options: [.atomic])
        } catch {
            logger.error("Workspace not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    // Connections

    /// Call once at launch.
    func attach(pool: ConnectionPool, navigationState: NavigationState) {
        self.pool = pool
        self.navigationState = navigationState
        observePool()
    }

    private func observePool() {
        guard let pool else { return }
        let connections = withObservationTracking { pool.connections } onChange: { [weak self] in
            Task { @MainActor in self?.observePool() }
        }
        let ids = Set(connections.map(\.id))
        for (id, tracker) in trackers where !ids.contains(id) {
            // A closed connection: its last state was flushed on disconnect.
            flush(tracker)
            trackers[id] = nil
            offers[id] = nil
        }
        for connection in connections where trackers[connection.id] == nil {
            trackers[connection.id] = track(connection)
        }
    }

    /// Per connection: its last capturable state and the pending save.
    @MainActor
    private final class Tracker {
        /// A manual reconnect's gap: the session it continues.
        struct Carried {
            let key: String
            let decided: Bool
        }

        weak var connection: ServerConnection?
        var cancellables = Set<AnyCancellable>()
        var snapshot: WorkspaceServer?
        var saveTask: Task<Void, Never>?
        var wasConnected = false
        /// Bumped per session, so a late decision of an earlier one is dropped.
        var session = 0
        var decided = false
        var applying = false
        /// The workspace of the open offer, as it was when offered (the file
        /// may take the user's new items meanwhile).
        var offered: WorkspaceServer?
        var carried: Carried?

        init(connection: ServerConnection) { self.connection = connection }
    }

    private func track(_ connection: ServerConnection) -> Tracker {
        let tracker = Tracker(connection: connection)
        let service = connection.viewModel.opcuaService
        // @Published emits before the value is stored: evaluate on the next turn.
        service.$connectionState
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak tracker] _ in
                guard let self, let tracker else { return }
                self.connectionStateChanged(tracker)
            }
            .store(in: &tracker.cancellables)
        // `.connected` comes before the namespace table, the capabilities and
        // a manual reconnect's restore; a workspace is resolved after them.
        service.$completedConnects
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak tracker] _ in
                guard let self, let tracker else { return }
                self.connectFinished(tracker)
            }
            .store(in: &tracker.cancellables)
        if service.isConnected {
            Task { [weak self, weak tracker] in
                guard let self, let tracker, !tracker.wasConnected else { return }
                self.connectFinished(tracker)
            }
        }
        Publishers.Merge(service.$planRevision.map { _ in () }, service.$loggedNodeIds.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak tracker] in
                guard let self, let tracker else { return }
                self.contentChanged(tracker)
            }
            .store(in: &tracker.cancellables)
        return tracker
    }

    private func connectionStateChanged(_ tracker: Tracker) {
        guard let connection = tracker.connection else { return }
        let service = connection.viewModel.opcuaService
        if let server = dialogConnects[connection.id], !service.hasClient, service.connectionState != .connecting {
            // The dialog's connect failed or was cancelled after the sheet closed.
            dialogConnects[connection.id] = nil
            dropPending(server)
        }
        guard !service.hasClient else { return }
        // Session over (Disconnect, a failed connect or the gap of a manual
        // reconnect): the last settled state is written now.
        let key = ConnectionProfile.normalizedURL(connection.viewModel.serverUrl)
        if service.isRestoringSubscriptions {
            // A manual reconnect keeps the plan through the gap and brings it back.
            if tracker.wasConnected { tracker.carried = Tracker.Carried(key: key, decided: tracker.decided) }
        } else if service.connectionState == .disconnected {
            tracker.carried = nil
        }
        if tracker.wasConnected { flush(tracker) }
        // The next session (maybe another server) starts from its own state.
        tracker.snapshot = nil
        tracker.wasConnected = false
        tracker.decided = false
        tracker.offered = nil
        offers[connection.id] = nil
    }

    /// A connect has finished (namespaces loaded, a manual reconnect's plan
    /// restored): decide what to restore once the hidden monitoring is set up.
    private func connectFinished(_ tracker: Tracker) {
        guard let connection = tracker.connection else { return }
        let service = connection.viewModel.opcuaService
        guard service.isConnected else { return }
        dialogConnects[connection.id] = nil
        let key = ConnectionProfile.normalizedURL(connection.viewModel.serverUrl)
        let continuesSession = tracker.carried?.key == key && tracker.carried?.decided == true
        tracker.carried = nil
        tracker.wasConnected = true
        tracker.decided = false
        tracker.offered = nil
        offers[connection.id] = nil
        tracker.session += 1
        let session = tracker.session
        Task { [weak self, weak tracker] in
            // The hidden subscription takes its slots after the user's plan.
            await service.hiddenMonitoringReady()
            guard let self, let tracker, tracker.session == session, tracker.wasConnected,
                  service.isConnected else { return }
            await self.decide(tracker, continuesSession: continuesSession)
        }
    }

    private func decide(_ tracker: Tracker, continuesSession: Bool) async {
        guard let connection = tracker.connection else { return }
        let viewModel = connection.viewModel
        let service = viewModel.opcuaService
        let key = ConnectionProfile.normalizedURL(viewModel.serverUrl)
        // A pending entry without items (a server of the last session) only
        // connects; the server's own saved workspace is offered as usual.
        if let pending = pendingApplies[key], pending.isEmpty {
            pendingApplies[key] = nil
            removeFromLaunchSession(key)
            if pending.connection.readOnly { viewModel.isReadOnly = true }
        }
        let saved = pendingApplies[key] == nil && !continuesSession ? savedWorkspace(for: key) : nil
        let decision = Self.restoreDecision(hasPendingApply: pendingApplies[key] != nil,
                                            planIsEmpty: service.plan.isEmpty,
                                            savedItemCount: saved?.itemCount ?? 0, autoRestore: autoRestore,
                                            continuesSession: continuesSession,
                                            isRestoring: service.isRestoringSubscriptions)
        switch decision {
        case .applyPending:
            guard let pending = pendingApplies.removeValue(forKey: key) else { return }
            removeFromLaunchSession(key)
            // A workspace file may mark a plant read-only: only ever tightened.
            if pending.connection.readOnly { viewModel.isReadOnly = true }
            await apply(pending, on: tracker)
        case .restoreAutomatically:
            if let saved { await apply(saved, on: tracker) }
        case .offer:
            if let saved {
                tracker.offered = saved
                offers[connection.id] = Offer(id: connection.id, key: key, itemCount: saved.itemCount, savedAt: saved.savedAt)
            }
            return
        case .nothing:
            break
        }
        tracker.decided = true
        contentChanged(tracker)
    }

    private func apply(_ server: WorkspaceServer, on tracker: Tracker) async {
        guard let connection = tracker.connection else { return }
        tracker.applying = true
        let report = await WorkspaceApplier.apply(server, to: connection.viewModel)
        tracker.applying = false
        WorkspaceApplier.post(report, serverName: ServerNaming.displayName(for: connection.viewModel, in: pool))
        tracker.decided = true
        contentChanged(tracker)
    }

    /// The user's answer to an offer.
    func acceptOffer(_ id: UUID) {
        guard let offer = offers.removeValue(forKey: id), let tracker = trackers[id],
              let saved = tracker.offered ?? savedWorkspace(for: offer.key) else { return }
        tracker.offered = nil
        Task { await apply(saved, on: tracker) }
    }

    func dismissOffer(_ id: UUID) {
        guard offers.removeValue(forKey: id) != nil, let tracker = trackers[id] else { return }
        tracker.offered = nil
        // From now on this session's changes replace the saved workspace.
        tracker.decided = true
    }

    private func contentChanged(_ tracker: Tracker) {
        guard let connection = tracker.connection, isCapturable(tracker) else { return }
        // Captured now (a disconnect right after must still find it), written debounced.
        tracker.snapshot = capture(connection, tracker)
        tracker.saveTask?.cancel()
        tracker.saveTask = Task { [weak self, weak tracker] in
            try? await Task.sleep(for: Self.saveDelay)
            guard !Task.isCancelled, let self, let tracker else { return }
            tracker.saveTask = nil
            // The event monitor's config arrives after the plan change.
            if let connection = tracker.connection, self.isCapturable(tracker) {
                tracker.snapshot = self.capture(connection, tracker)
            }
            self.flush(tracker)
            self.saveLastSession()
        }
    }

    /// The connection's state to save; with an open offer merged into the
    /// offered workspace.
    private func capture(_ connection: ServerConnection, _ tracker: Tracker) -> WorkspaceServer {
        let snapshot = WorkspaceApplier.snapshot(of: connection.viewModel)
        guard offers[connection.id] != nil, let offered = tracker.offered else { return snapshot }
        return Self.merging(offered, with: snapshot)
    }

    private func isCapturable(_ tracker: Tracker) -> Bool {
        guard let connection = tracker.connection else { return false }
        let service = connection.viewModel.opcuaService
        return Self.mayCapture(isConnected: service.isConnected, isRestoring: service.isRestoringSubscriptions,
                               isReconnecting: service.isReconnecting, decided: tracker.decided,
                               applying: tracker.applying, offerPending: offers[connection.id] != nil)
    }

    private func flush(_ tracker: Tracker) {
        tracker.saveTask?.cancel()
        tracker.saveTask = nil
        guard let snapshot = tracker.snapshot else { return }
        saveAutomatic(snapshot)
    }

    /// Quit: every connection's current state, plus the session (servers
    /// still open) for "Restore the last session at launch".
    func saveForQuit() {
        for tracker in trackers.values {
            if isCapturable(tracker), let connection = tracker.connection {
                tracker.snapshot = capture(connection, tracker)
            }
            flush(tracker)
        }
        saveLastSession(atQuit: true)
    }

    /// Servers with a session now (connected or reconnecting), each with its
    /// last settled state.
    private func saveLastSession(atQuit: Bool = false) {
        guard let pool else { return }
        var servers: [WorkspaceServer] = []
        for connection in pool.connections {
            let viewModel = connection.viewModel
            guard viewModel.opcuaService.hasClient, !viewModel.serverUrl.isEmpty else { continue }
            // Not settled yet (an offer waits): the server's saved workspace.
            let key = ConnectionProfile.normalizedURL(viewModel.serverUrl)
            let snapshot = trackers[connection.id]?.snapshot ?? savedWorkspace(for: key)
            servers.append(snapshot ?? WorkspaceServer(connection: WorkspaceApplier.connection(for: viewModel)))
        }
        guard !servers.isEmpty else {
            // Quit with nothing open: the next launch offers no older session.
            // During the run an earlier file stays until the next save with servers.
            if atQuit { try? FileManager.default.removeItem(at: lastSessionURL) }
            return
        }
        write(WorkspaceDocument(servers: servers), to: lastSessionURL)
    }

    // Launch

    /// Settings: offers the last session's servers (connects on demand) and
    /// restores their items when they connect.
    func restoreLastSessionIfEnabled() {
        guard defaults.bool(forKey: Self.restoreSessionAtLaunchKey), let session = savedLastSession(),
              !session.servers.isEmpty else { return }
        launchSession = session
        for server in session.servers { pendingApplies[server.key] = server }
    }

    func connectLaunchSession() {
        guard let session = launchSession else { return }
        launchSession = nil
        Task { await open(session) }
    }

    func dismissLaunchSession() {
        guard let session = launchSession else { return }
        launchSession = nil
        for server in session.servers where pendingApplies[server.key] == server {
            pendingApplies[server.key] = nil
        }
    }

    private func removeFromLaunchSession(_ key: String) {
        guard var session = launchSession else { return }
        session.servers.removeAll { $0.key == key }
        launchSession = session.servers.isEmpty ? nil : session
    }

    // Workspace files

    /// Every connection with a session (or a server URL in use).
    func document() -> WorkspaceDocument? {
        guard let pool else { return nil }
        let servers = pool.connections.map(\.viewModel)
            .filter { $0.isConnected || $0.opcuaService.hasClient }
            .map { WorkspaceApplier.snapshot(of: $0) }
        return servers.isEmpty ? nil : WorkspaceDocument(servers: servers)
    }

    /// Servers of `document` that opening it would connect to (no connection
    /// serves them yet), so the user can confirm before any host is contacted.
    /// Before the windows exist (a file opened from the Finder at launch)
    /// every server of the file is listed: none can be in use yet, and the
    /// question must not be skipped.
    func serversToContact(in document: WorkspaceDocument) -> [WorkspaceServer] {
        var seen: Set<String> = []
        return document.servers.filter { server in
            (pool?.connection(serving: server.connection.url) == nil) && seen.insert(server.key).inserted
        }
    }

    /// Opens a workspace: connected servers get their items at once, others
    /// are connected (directly when no trust or login is needed, else in the
    /// connection dialog, one after the other) and get them on connect.
    func open(_ document: WorkspaceDocument) async {
        guard let pool, let navigationState else { return }
        var connected: [(WorkspaceServer, Tracker)] = []
        var direct: [WorkspaceServer] = []
        for server in document.servers {
            let url = server.connection.url
            if let alias = server.connection.alias, !alias.isEmpty, ServerAliasStore.shared.alias(for: url) == nil {
                ServerAliasStore.shared.setAlias(alias, for: url)
            }
            if let connection = pool.connections.first(where: {
                $0.viewModel.isConnected && ConnectionProfile.normalizedURL($0.viewModel.serverUrl) == server.key
            }), let tracker = trackers[connection.id] {
                offers[connection.id] = nil
                tracker.offered = nil
                if server.connection.readOnly { connection.viewModel.isReadOnly = true }
                connected.append((server, tracker))
                continue
            }
            pendingApplies[server.key] = server
            // Connecting or reconnecting already: applied once it is up.
            if pool.connection(serving: url) != nil { continue }
            if Self.connectsDirectly(server.connection, profile: profile(for: server.connection.url)) {
                direct.append(server)
            } else {
                ensureProfile(for: server.connection)
                dialogQueue.append(server)
            }
        }
        advanceDialogQueue()
        // Targets are chosen up front (a free connection is taken once), then
        // everything runs side by side: an unreachable server must not hold
        // up the others until its connect timeout.
        let targets = prepareDirectConnects(direct, pool: pool, navigationState: navigationState)
        await withTaskGroup(of: Void.self) { group in
            for (server, tracker) in connected {
                group.addTask { await self.apply(server, on: tracker) }
            }
            for (server, viewModel) in targets {
                group.addTask { await self.connectDirectly(server, viewModel: viewModel) }
            }
        }
    }

    /// The saved settings of a server on this Mac, if any.
    private func profile(for url: String) -> ConnectionProfile? {
        ConnectionProfileStore.profile(for: url, in: ConnectionProfileStore.load(from: defaults))
    }

    /// A workspace server is connected without the dialog only when neither
    /// the file nor the settings saved on this Mac ask for a certificate, a
    /// login or a reverse connection: a file must never lower the security
    /// the user chose for a server.
    static func connectsDirectly(_ settings: WorkspaceConnection, profile: ConnectionProfile?) -> Bool {
        guard settings.connectsWithoutDialog else { return false }
        guard let profile else { return true }
        if profile.isReverse { return false }
        if let mode = profile.securityMode, mode != .none { return false }
        if let auth = profile.authType, auth != .anonymous { return false }
        return true
    }

    /// Read only when the file or the server's saved settings ask for it:
    /// a file can make a plant read-only, never writable.
    static func directConnectIsReadOnly(_ settings: WorkspaceConnection, profile: ConnectionProfile?) -> Bool {
        settings.readOnly || profile?.readOnly == true
    }

    /// No certificate to trust and no login: the same settings the dialog
    /// would use, without it. A free (never used) connection is taken first.
    private func prepareDirectConnects(_ servers: [WorkspaceServer], pool: ConnectionPool,
                                       navigationState: NavigationState) -> [(WorkspaceServer, MainViewModel)] {
        let active = pool.activeViewModel
        var activeIsFree = !active.isConnected && !active.opcuaService.hasClient && active.connectionState != .connecting
            && !active.hasEverConnected
        return servers.map { server in
            let target = activeIsFree ? active : pool.addConnection(navigationState: navigationState, activate: false).viewModel
            activeIsFree = false
            var config = MainViewModel.defaultConfiguration()
            config.securityMode = .none
            config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
            config.authType = .anonymous
            target.serverUrl = server.connection.url
            target.configuration = config
            target.isReadOnly = Self.directConnectIsReadOnly(server.connection,
                                                             profile: profile(for: server.connection.url))
            return (server, target)
        }
    }

    private func connectDirectly(_ server: WorkspaceServer, viewModel: MainViewModel) async {
        await viewModel.connect()
        // Failed: a later manual connect must not pick up this file's items.
        if !viewModel.isConnected, pool?.connection(serving: server.connection.url) == nil {
            dropPending(server)
        }
    }

    private func dropPending(_ server: WorkspaceServer) {
        guard pendingApplies[server.key] == server else { return }
        pendingApplies[server.key] = nil
        removeFromLaunchSession(server.key)
    }

    /// The dialog loads the server's profile; a workspace from another Mac
    /// brings its settings (never a password) when there is none yet.
    private func ensureProfile(for settings: WorkspaceConnection) {
        let profiles = ConnectionProfileStore.load(from: defaults)
        guard ConnectionProfileStore.profile(for: settings.url, in: profiles) == nil else { return }
        let mode: OPCUAEndpoint.SecurityMode? = switch settings.securityMode {
        case .none?: OPCUAEndpoint.SecurityMode.none
        case .sign?: .sign
        case .signAndEncrypt?: .signAndEncrypt
        case nil: nil
        }
        let auth: OPCUAClientConfiguration.AuthenticationType = switch settings.authentication {
        case .anonymous: .anonymous
        case .userPassword: .userPassword
        case .certificate: .certificate
        }
        let profile = ConnectionProfile(url: settings.url, lastConnected: .distantPast, securityMode: mode,
                                        securityPolicyUri: settings.securityPolicyUri, authType: auth,
                                        username: settings.username, readOnly: settings.readOnly)
        ConnectionProfileStore.save(ConnectionProfileStore.recording(profile, replacing: nil, in: profiles), to: defaults)
    }

    /// Presents the connection dialog for the next queued server once no
    /// sheet is open (the main window calls this when its sheet closes).
    func advanceDialogQueue() {
        guard let pool, let navigationState, !navigationState.showConnectionSheet else { return }
        if let presented = presentedDialog {
            presentedDialog = nil
            // The dialog closed: without a connection to its server the items
            // must not wait for a later manual connect.
            if let connection = pool.connection(serving: presented.connection.url) {
                if !connection.viewModel.isConnected { dialogConnects[connection.id] = presented }
            } else {
                dropPending(presented)
            }
        }
        while let next = dialogQueue.first {
            dialogQueue.removeFirst()
            // Connected meanwhile (by hand or another path): nothing to ask.
            if pool.connection(serving: next.connection.url) != nil { continue }
            presentedDialog = next
            MainWindow.show()
            pool.openRecentServer(next.connection.url, asAdditionalConnection: true, navigationState: navigationState)
            return
        }
    }

    func cancelDialogQueue() {
        for server in dialogQueue where pendingApplies[server.key] == server { pendingApplies[server.key] = nil }
        dialogQueue = []
    }

    // Item lists

    /// Imports items into the connection's Data Monitor (its target
    /// subscription, else the default one). Nodes it monitors already in
    /// that subscription are skipped.
    func importItems(_ result: WorkspaceItemList.ParseResult, into viewModel: MainViewModel) async {
        guard viewModel.isConnected else {
            ToastManager.shared.warning(String(localized: "Connect to a server first"),
                                        message: String(localized: "Items are imported into the Data Monitor of the shown connection."))
            return
        }
        let service = viewModel.opcuaService
        let subscriptionId: UInt32
        do {
            subscriptionId = try await service.ensureSubscription(
                preferred: viewModel.monitorStore.addCoordinator.targetSubscriptionId)
        } catch {
            ToastManager.shared.error(String(localized: "Import Failed"), message: error.localizedDescription)
            return
        }
        let items = result.entries.map {
            $0.item(defaultSampling: OPCUAService.settingsSamplingInterval, defaultQueue: OPCUAService.settingsQueueSize)
        }
        let server = WorkspaceServer(connection: WorkspaceApplier.connection(for: viewModel),
                                     subscriptions: [WorkspaceSubscription(publishingInterval: 0, items: items)])
        let plan = WorkspaceApplyPlan.make(from: server, namespaces: service.namespaceArray,
                                           alreadyMonitored: viewModel.monitoredNodeIds(in: subscriptionId),
                                           keepsEmptySubscriptions: false)
        var report = WorkspaceApplyReport(skipped: plan.skippedCount, issues: plan.issues)
        let requests = plan.subscriptions.flatMap(\.requests)
        if !requests.isEmpty {
            do {
                let outcomes = try await service.createMonitoredItems(requests, subscriptionId: subscriptionId)
                for (request, outcome) in zip(requests, outcomes) {
                    switch outcome {
                    case .success: report.created += 1
                    case .failure(let error):
                        report.issues.append(WorkspaceIssue(name: request.displayName, nodeId: request.nodeId.toString(),
                                                            reason: .rejected(error.localizedDescription)))
                    }
                }
            } catch {
                report.issues += requests.map {
                    WorkspaceIssue(name: $0.displayName, nodeId: $0.nodeId.toString(), reason: .rejected(error.localizedDescription))
                }
            }
        }
        report.issues += result.problems.map { WorkspaceIssue(name: $0, nodeId: "", reason: .invalidNodeId) }
        Self.postImport(report, serverName: ServerNaming.displayName(for: viewModel, in: pool))
    }

    private static func postImport(_ report: WorkspaceApplyReport, serverName: String) {
        var message = String(localized: "\(report.created) items added to the Data Monitor of \(serverName)")
        if report.skipped > 0 { message += ", " + String(localized: "\(report.skipped) already monitored") }
        guard report.hasProblems else {
            ToastManager.shared.success(String(localized: "Items Imported"), message: message)
            return
        }
        let first = report.issues.prefix(5).map { $0.nodeId.isEmpty ? $0.name : $0.message }.joined(separator: "\n")
        ToastManager.shared.warning(String(localized: "\(report.issues.count) items not imported"),
                                    message: message + "\n" + first)
    }

    /// The connection's monitored items as a plain list (requested settings).
    func itemList(of viewModel: MainViewModel) -> [WorkspaceItemListEntry] {
        WorkspaceApplier.snapshot(of: viewModel).subscriptions.flatMap(\.items).map(WorkspaceItemListEntry.init)
    }
}
