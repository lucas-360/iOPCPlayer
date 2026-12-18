//
//  ConnectionPool.swift
//  OPC_player
//
//  Several server connections at once; the main window shows the active one
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Combine
import Observation

/// One server connection with its own client, browse tree, subscriptions,
/// events, recording session and type registry (all inside its view model).
@MainActor
final class ServerConnection: Identifiable {
    let id = UUID()
    let viewModel: MainViewModel
    /// Browser and monitor state of this connection while another one is shown.
    fileprivate var savedNavigation = NavigationState.ConnectionSnapshot()

    fileprivate init(viewModel: MainViewModel) {
        self.viewModel = viewModel
    }
}

/// All open server connections. Inactive ones keep running in the background
/// (subscriptions, recording); the UI follows `active`.
@MainActor
@Observable
final class ConnectionPool {
    private(set) var connections: [ServerConnection]
    private(set) var activeID: UUID
    /// Connection added for "Add Server…" until it is used; dropped again when
    /// the dialog is closed without connecting.
    @ObservationIgnored private var provisionalID: UUID?
    @ObservationIgnored private var previousActiveID: UUID?
    /// Added with `activate: false`: shown once its first session is up.
    @ObservationIgnored private(set) var pendingActivationID: UUID?

    /// The NodeSet editors are shared by all connections (one model per app).
    @ObservationIgnored private let nodeSetEditorVM: ProfessionalNodeSetEditorViewModel
    @ObservationIgnored private let classicNodeSetVM: NodeSetEditorViewModel

    /// The app's navigation state (remapped item ids after a reconnect go to
    /// it for the active connection). Set by `attach` and every call that
    /// passes it.
    @ObservationIgnored private weak var navigationState: NavigationState?
    @ObservationIgnored private var observers: [UUID: Set<AnyCancellable>] = [:]
    @ObservationIgnored private let power = PowerActivityController()

    init() {
        let first = MainViewModel()
        nodeSetEditorVM = first.nodeSetEditorVM
        classicNodeSetVM = first.classicNodeSetVM
        let connection = ServerConnection(viewModel: first)
        connections = [connection]
        activeID = connection.id
        CustomTypeRegistry.active = first.opcuaService.typeRegistry
        observe(connection)
    }

    /// Call once at startup with the app's navigation state.
    func attach(navigationState: NavigationState) {
        self.navigationState = navigationState
    }

    /// Per connection: item id remaps for the navigation state, and the
    /// power activity (App Nap / idle sleep) across all connections.
    private func observe(_ connection: ServerConnection) {
        let service = connection.viewModel.opcuaService
        var set = Set<AnyCancellable>()
        service.$monitoredItemRemap
            .compactMap { $0 }
            .sink { [weak self, weak connection] remap in
                guard let self, let connection else { return }
                if connection.id == self.activeID, let navigationState = self.navigationState ?? NavigationState.latest {
                    navigationState.apply(remap)
                } else {
                    connection.savedNavigation.apply(remap)
                }
            }
            .store(in: &set)
        // @Published emits before the value is stored: evaluate on the next turn.
        Publishers.Merge3(service.$connectionState.map { _ in () },
                          service.$isReconnecting.map { _ in () },
                          service.$persistToDatabase.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.updatePowerActivity() }
            .store(in: &set)
        // A connection added in the background becomes visible once it works.
        service.$connectionState
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak connection] state in
                guard let self, let connection, state.isConnected, self.pendingActivationID == connection.id else { return }
                self.pendingActivationID = nil
                guard let navigationState = self.navigationState ?? NavigationState.latest else { return }
                self.activate(connection.id, navigationState: navigationState)
            }
            .store(in: &set)
        observers[connection.id] = set
    }

    private func updatePowerActivity() {
        let alive = connections.filter { $0.viewModel.opcuaService.hasClient }
        power.update(clientAlive: !alive.isEmpty,
                     recording: alive.contains { $0.viewModel.opcuaService.persistToDatabase })
    }

    private func forget(_ id: UUID) {
        observers.removeValue(forKey: id)
        if pendingActivationID == id { pendingActivationID = nil }
        updatePowerActivity()
        // Scans of a removed connection are released even without an open explorer window.
        ExplorerStore.shared.prune(keeping: Set(connections.map(\.id)))
    }

    var active: ServerConnection {
        connections.first { $0.id == activeID } ?? connections[0]
    }

    var activeViewModel: MainViewModel { active.viewModel }

    var hasSeveralConnections: Bool { connections.count > 1 }

    var connectedCount: Int { connections.count { $0.viewModel.isConnected } }

    // Managing connections

    /// New, still unconnected connection. `activate: true` shows it at once
    /// so the connection dialog configures the visible view model. With
    /// `false` the current connection stays visible and the new one becomes
    /// active only after its first successful connect (`pendingActivationID`),
    /// so windows that follow `activeID` never switch to an empty connection.
    /// `discardIfUnused()` removes it if it was never used.
    @discardableResult
    func addConnection(navigationState: NavigationState, activate: Bool = true) -> ServerConnection {
        self.navigationState = navigationState
        // An unused entry from a previous "Add Server…" is reused, not duplicated.
        if let unused = connections.first(where: { Self.isUnused($0) }) {
            previousActiveID = activeID == unused.id ? previousActiveID : activeID
            provisionalID = unused.id
            if activate || unused.id == activeID {
                pendingActivationID = nil
                self.activate(unused.id, navigationState: navigationState)
            } else {
                pendingActivationID = unused.id
            }
            return unused
        }
        let viewModel = MainViewModel(nodeSetEditorVM: nodeSetEditorVM, classicNodeSetVM: classicNodeSetVM)
        let connection = ServerConnection(viewModel: viewModel)
        viewModel.isActiveConnection = false
        connections.append(connection)
        observe(connection)
        previousActiveID = activeID
        provisionalID = connection.id
        if activate {
            self.activate(connection.id, navigationState: navigationState)
        } else {
            pendingActivationID = connection.id
        }
        return connection
    }

    /// Never had a session and none is being set up. A discovery or a failed
    /// attempt does not count as use.
    private static func isUnused(_ connection: ServerConnection) -> Bool {
        let viewModel = connection.viewModel
        return !viewModel.hasEverConnected && !viewModel.isConnected && !viewModel.isReconnecting
            && viewModel.connectionState != .connecting
    }

    /// Called when the connection dialog closes: a just-added connection that
    /// never connected is removed and the previous one shown again.
    func discardIfUnused(navigationState: NavigationState) {
        self.navigationState = navigationState
        guard let id = provisionalID else { return }
        provisionalID = nil
        guard let connection = connections.first(where: { $0.id == id }),
              Self.isUnused(connection), connections.count > 1 else { return }
        let wasActive = id == activeID
        connections.removeAll { $0.id == id }
        forget(id)
        // A connection added in the background was never shown.
        guard wasActive else { return }
        let fallback = previousActiveID.flatMap { prev in connections.first { $0.id == prev } } ?? connections[0]
        activate(fallback.id, navigationState: navigationState, force: true)
    }

    /// Shows `id` in the UI; per-connection browser/monitor state is swapped.
    func activate(_ id: UUID, navigationState: NavigationState, force: Bool = false) {
        self.navigationState = navigationState
        guard force || id != activeID,
              let target = connections.first(where: { $0.id == id }) else { return }
        if let current = connections.first(where: { $0.id == activeID }) {
            current.savedNavigation = navigationState.connectionSnapshot
            current.viewModel.isActiveConnection = false
        }
        navigationState.restore(target.savedNavigation)
        target.viewModel.isActiveConnection = true
        CustomTypeRegistry.active = target.viewModel.opcuaService.typeRegistry
        activeID = id
        // Switching between other connections keeps a background provisional one.
        if id != provisionalID, pendingActivationID != provisionalID { provisionalID = nil }
        if id == pendingActivationID { pendingActivationID = nil }
    }

    /// Disconnects and removes a connection; the last one always stays.
    func close(_ id: UUID, navigationState: NavigationState) async {
        guard let connection = connections.first(where: { $0.id == id }) else { return }
        await connection.viewModel.disconnect()
        guard connections.count > 1 else { return }
        if id == activeID, let next = connections.first(where: { $0.id != id }) {
            activate(next.id, navigationState: navigationState)
        }
        connections.removeAll { $0.id == id }
        forget(id)
        if provisionalID == id { provisionalID = nil }
    }

    /// Activates the next/previous connection (wraps around).
    func cycle(by offset: Int, navigationState: NavigationState) {
        guard connections.count > 1, let index = connections.firstIndex(where: { $0.id == activeID }) else { return }
        let next = (index + offset + connections.count) % connections.count
        activate(connections[next].id, navigationState: navigationState)
    }

    /// Disconnects every connection in parallel (app termination), also
    /// those still reconnecting, so a hung server cannot hold up the others.
    func disconnectAll() async {
        let viewModels = connections.map(\.viewModel).filter {
            $0.opcuaService.hasClient || $0.connectionState == .connecting
        }
        await withTaskGroup(of: Void.self) { group in
            for viewModel in viewModels {
                group.addTask { await viewModel.disconnect() }
            }
        }
    }
}
