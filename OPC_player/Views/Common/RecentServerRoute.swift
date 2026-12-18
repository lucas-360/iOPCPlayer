//
//  RecentServerRoute.swift
//  OPC_player
//
//  Where File ▸ Open Recent takes a remembered server: an open connection,
//  a new parallel connection or the connection dialog (unit tested)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

enum RecentServerRoute: Equatable, Sendable {
    /// A connection already talks to the server (or keeps its session after
    /// the reconnect stopped): show it instead of connecting twice.
    case activate(UUID)
    /// Add a parallel connection, then open the dialog there, so the running
    /// session (also a stopped one waiting for Retry Now) stays untouched.
    case addAndOpen
    /// Open the dialog on the shown connection.
    case open

    /// The state of one connection the decision needs.
    struct Candidate: Sendable {
        let id: UUID
        let url: String
        /// Connected, connecting or reconnecting.
        let isServing: Bool
        /// The automatic reconnect stopped; client and subscriptions are kept.
        let isReconnectStopped: Bool

        /// The connection is in use: it must not be replaced by a new connect.
        var isInUse: Bool { isServing || isReconnectStopped }
    }

    static func resolve(url: String, asAdditionalConnection: Bool,
                        connections: [Candidate], activeID: UUID) -> RecentServerRoute {
        let key = ConnectionProfile.normalizedURL(url)
        if let existing = connections.first(where: { $0.isInUse && ConnectionProfile.normalizedURL($0.url) == key }) {
            return .activate(existing.id)
        }
        let activeInUse = connections.first { $0.id == activeID }?.isInUse ?? false
        return asAdditionalConnection && activeInUse ? .addAndOpen : .open
    }
}

extension RecentServerRoute.Candidate {
    @MainActor
    init(_ connection: ServerConnection) {
        let viewModel = connection.viewModel
        self.init(id: connection.id, url: viewModel.serverUrl,
                  isServing: viewModel.isConnected || viewModel.connectionState == .connecting
                      || viewModel.isReconnecting,
                  isReconnectStopped: viewModel.isReconnectStopped)
    }
}
