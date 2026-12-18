//
//  MethodViewModel.swift
//  OPC_player
//
//  Handles OPC UA method discovery and invocation
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Observation

@MainActor
@Observable
final class MethodViewModel {
    @ObservationIgnored unowned let main: MainViewModel

    /// Typed inputs, results and history of the main window (kept per method).
    let session = MethodCallSession()

    /// Method whose arguments are being read (spinner in the Method tab).
    private(set) var loadingMethodId: OPCUANodeId?
    /// Failure of the last argument read, for the Method tab's retry view.
    private(set) var loadFailure: (methodId: OPCUANodeId, message: String)?

    // Latest request wins; earlier, slower responses are dropped.
    @ObservationIgnored private var loadGeneration = 0

    init(main: MainViewModel) {
        self.main = main
    }

    /// Reads the arguments of `methodId` on `objectId` into
    /// `main.selectedMethod`. False when the read failed or was superseded.
    @discardableResult
    func loadMethodInfo(methodId: OPCUANodeId, objectId: OPCUANodeId) async -> Bool {
        loadGeneration &+= 1
        let generation = loadGeneration
        loadingMethodId = methodId
        loadFailure = nil
        defer {
            if generation == loadGeneration { loadingMethodId = nil }
        }
        do {
            let info = try await main.opcuaService.getMethodInfo(methodId: methodId, objectId: objectId)
            guard isStillRelevant(generation: generation, methodId: methodId) else { return false }
            main.selectedMethod = info
            return true
        } catch {
            guard isStillRelevant(generation: generation, methodId: methodId) else { return false }
            // Shown in the Method tab with a retry button (no modal alert).
            loadFailure = (methodId, error.localizedDescription)
            return false
        }
    }

    /// The selection moved to another node: forget the previous method's state.
    func resetLoadState() {
        loadGeneration &+= 1
        loadingMethodId = nil
        loadFailure = nil
    }

    func noteLoading(methodId: OPCUANodeId) {
        loadingMethodId = methodId
        loadFailure = nil
    }

    func noteLoadFailure(methodId: OPCUANodeId, message: String) {
        loadingMethodId = nil
        loadFailure = (methodId, message)
    }

    /// Error text when reading `methodId`'s arguments failed.
    func loadError(for methodId: OPCUANodeId) -> String? {
        loadFailure?.methodId == methodId ? loadFailure?.message : nil
    }

    func isLoading(_ methodId: OPCUANodeId) -> Bool {
        loadingMethodId == methodId
    }

    /// `main.selectedMethod` when it belongs to the selected node (never a
    /// method left over from an earlier selection).
    var methodForSelection: OPCUAMethodInfo? {
        guard let method = main.selectedMethod,
              let node = main.selectedNode, node.nodeId == method.methodId else { return nil }
        return method
    }

    /// False if a newer load started or the selection moved to another node.
    private func isStillRelevant(generation: Int, methodId: OPCUANodeId) -> Bool {
        guard generation == loadGeneration else { return false }
        if let selected = main.selectedNode, selected.nodeId != methodId { return false }
        return true
    }

    /// Name of the object the selected method belongs to (for the history).
    var contextName: String {
        main.selectedNode?.parent?.displayName ?? main.selectedMethod?.objectId.toString() ?? ""
    }
}
