//
//  ConnectionPool+Recent.swift
//  OPC_player
//
//  Opening a remembered server from File › Open Recent or the connection
//  dialog, optionally as an additional parallel connection.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

extension ConnectionPool {
    /// The connection that already talks to `url` (connected, connecting,
    /// reconnecting, or kept after the reconnect stopped), compared by the
    /// normalized URL. Same rule as `RecentServerRoute`.
    func connection(serving url: String) -> ServerConnection? {
        let key = ConnectionProfile.normalizedURL(url)
        return connections.first { connection in
            let candidate = RecentServerRoute.Candidate(connection)
            return candidate.isInUse && ConnectionProfile.normalizedURL(candidate.url) == key
        }
    }

    /// Connection added in the background (`addConnection(activate: false)`)
    /// that has not been used yet: the connection dialog configures it
    /// instead of the visible one. It becomes visible after its first
    /// successful connect; nil when there is none.
    var pendingConnection: ServerConnection? {
        guard let id = pendingActivationID, id != activeID,
              let connection = connections.first(where: { $0.id == id }) else { return nil }
        let viewModel = connection.viewModel
        let unused = !viewModel.hasEverConnected && !viewModel.isConnected && !viewModel.isReconnecting
            && viewModel.connectionState != .connecting
        return unused ? connection : nil
    }

    /// Opens a remembered server. A connection that already serves it (also
    /// one kept after its reconnect stopped) is shown instead of connecting
    /// twice. With `asAdditionalConnection` while the active connection is in
    /// use, a new connection is added in the background first, so the running
    /// session stays untouched and visible until the new one has connected;
    /// the dialog then loads the server's profile (`profileID` when several
    /// share the URL), configures the added connection and connects on the
    /// user's confirmation (or by itself with `autoConnect`, see
    /// `ConnectionActions.connectsWithoutInput`).
    func openRecentServer(_ url: String, profileID: UUID? = nil, asAdditionalConnection: Bool,
                          navigationState: NavigationState, autoConnect: Bool = false) {
        let route = RecentServerRoute.resolve(url: url, asAdditionalConnection: asAdditionalConnection,
                                              connections: connections.map(RecentServerRoute.Candidate.init),
                                              activeID: activeID)
        switch route {
        case .activate(let id):
            discardIfUnused(navigationState: navigationState)
            activate(id, navigationState: navigationState)
            return
        case .addAndOpen:
            addConnection(navigationState: navigationState, activate: false)
        case .open:
            break
        }
        navigationState.openConnectionDialog(prefilledWith: url, profileID: profileID, autoConnect: autoConnect)
    }
}
