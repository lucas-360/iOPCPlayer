//
//  ServerHistoryHandoff.swift
//  OPC_player
//
//  Hands a node from the browser to the History tab's Server History read
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Observation

/// Superseded by `NavigationState.openHistory(_:)` (the History view takes
/// `NavigationState.historyRequest`); the browser no longer uses this type.
/// Kept for reference only; archive/ is not part of the build.
///
/// "Read Server History" in the browser: the node waits here until the
/// History tab takes it (`take()`), sets Server History as the source and
/// fills in the NodeId. When no History view took it shortly after the
/// switch, a toast tells the user how to continue by hand.
@MainActor
@Observable
final class ServerHistoryHandoff {
    struct Request: Equatable, Sendable {
        let nodeId: OPCUANodeId
        let displayName: String
    }

    static let shared = ServerHistoryHandoff()

    /// Node waiting for the History tab (nil when none).
    private(set) var pending: Request?

    func request(_ request: Request) {
        pending = request
    }

    /// Returns and clears the waiting node.
    func take() -> Request? {
        defer { pending = nil }
        return pending
    }

    /// Time the History tab gets to take the request before the toast shows.
    nonisolated static let consumeGrace: Duration = .milliseconds(500)

    /// Queues `nodeId` and switches to the History tab.
    static func open(nodeId: OPCUANodeId, displayName: String, navigationState: NavigationState) {
        let request = Request(nodeId: nodeId, displayName: displayName)
        shared.request(request)
        navigationState.selectedTab = .history
        Task {
            try? await Task.sleep(for: consumeGrace)
            guard shared.pending == request else { return }
            ToastManager.postInfo(String(localized: "Server History"),
                                  message: String(localized: "Choose Server History and “Use Selected Node”."))
        }
    }
}
