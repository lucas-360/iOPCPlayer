//
//  ExplorerStore.swift
//  OPC_player
//
//  Per-connection state of the Data Points and Methods & Programs windows:
//  one shared address space scan, both window models and the call history
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Observation
import SwiftUI

/// The explorer windows follow the active connection. Their models live
/// here per connection, so switching servers or a short reconnect keeps
/// scan, details, filters, inputs and call history.
@MainActor
final class ExplorerStore {
    static let shared = ExplorerStore()

    private var contexts: [UUID: ExplorerConnectionContext] = [:]

    func context(for connection: ServerConnection, in pool: ConnectionPool) -> ExplorerConnectionContext {
        // Cheap set comparison; releases removed connections early, not only
        // when a window opens for a new one.
        prune(keeping: Set(pool.connections.map(\.id)))
        if let context = contexts[connection.id] { return context }
        let context = ExplorerConnectionContext(connectionId: connection.id, viewModel: connection.viewModel)
        contexts[connection.id] = context
        return context
    }

    /// Closed connections release their scan and models.
    func prune(keeping ids: Set<UUID>) {
        guard contexts.keys.contains(where: { !ids.contains($0) }) else { return }
        for (id, context) in contexts where !ids.contains(id) {
            contexts[id] = nil
            // Runs from a view body: stop its tasks after the update.
            Task { context.close() }
        }
    }
}

/// Which explorer window asks.
enum ExplorerWindowKind: Hashable, Sendable {
    case dataPoints, methods

    /// Node classes the window needs browsed: methods are components of
    /// objects only, data points can sit below variables (structure members).
    var expandedClasses: Set<OPCUANodeClass> {
        switch self {
        case .dataPoints: return [.object, .variable]
        case .methods: return [.object]
        }
    }
}

/// Session state as the explorer windows see it.
enum ExplorerConnectionPhase: Hashable, Sendable {
    case connected
    /// The session dropped and the client reconnects: keep everything.
    case reconnecting
    case disconnected
}

@MainActor
@Observable
final class ExplorerConnectionContext: Identifiable {
    let connectionId: UUID
    let crawler = AddressSpaceCrawler()
    let dataPoints: DataPointExplorerModel
    let methods: MethodExplorerModel
    /// Inputs, results and history of method calls; replaced when the
    /// endpoint or the namespace table changes, so a history entry never runs
    /// on another server (a replaced PLC can answer at the same URL).
    private(set) var callSession = MethodCallSession(postsToasts: false)
    /// Server the call history belongs to.
    private(set) var callSessionEndpoint: String?
    /// Namespace table the call history belongs to (empty: not known yet).
    @ObservationIgnored private var callSessionNamespaces: [String] = []
    /// Server and namespace table of the scan (node ids are only valid there).
    private(set) var scannedEndpoint: String?
    /// `MainViewModel.addressSpaceGeneration` the scan started at (or the
    /// user dismissed the change notice at).
    private(set) var scannedGeneration: Int?
    @ObservationIgnored private var scannedNamespaces: [String] = []
    @ObservationIgnored private weak var viewModel: MainViewModel?
    @ObservationIgnored private var openWindows: Set<ExplorerWindowKind> = []
    /// The scan was stopped because no window showed it.
    @ObservationIgnored private var pausedForClosedWindows = false

    var id: UUID { connectionId }

    init(connectionId: UUID, viewModel: MainViewModel) {
        self.connectionId = connectionId
        self.viewModel = viewModel
        dataPoints = DataPointExplorerModel(crawler: crawler)
        methods = MethodExplorerModel(crawler: crawler)
        dataPoints.attach(viewModel: viewModel)
        methods.attach(service: viewModel.opcuaService)
    }

    private var service: OPCUAService? { viewModel?.opcuaService }

    /// Phase of a view model's connection.
    static func phase(of viewModel: MainViewModel) -> ExplorerConnectionPhase {
        if viewModel.isConnected { return .connected }
        // A client that lost its session keeps it and reconnects (also after
        // the automatic attempts stopped: Retry is offered in the main window).
        // disconnectedSince is observable and ends with a real disconnect.
        if viewModel.isReconnecting || viewModel.disconnectedSince != nil { return .reconnecting }
        return viewModel.opcuaService.hasClient ? .reconnecting : .disconnected
    }

    // Windows

    func windowOpened(_ kind: ExplorerWindowKind) {
        openWindows.insert(kind)
    }

    /// No window shows this connection any more: stop browsing, keep the queue.
    func windowClosed(_ kind: ExplorerWindowKind) {
        openWindows.remove(kind)
        guard openWindows.isEmpty, crawler.isRunning else { return }
        crawler.cancel()
        pausedForClosedWindows = true
    }

    /// Called by the windows whenever phase, endpoint or namespace table change.
    func sync(for kind: ExplorerWindowKind) {
        guard let viewModel, let service else { return }
        openWindows.insert(kind)
        switch Self.phase(of: viewModel) {
        case .reconnecting, .disconnected:
            // Keep everything; the scan continues where it stopped.
            crawler.interrupt()
            dataPoints.connectionLost()
        case .connected:
            let endpoint = service.endpointUrl
            let namespaces = viewModel.namespaceArray
            // The namespace table arrives shortly after the session; an empty
            // one is not a change (a later sync compares again).
            let sameTable = namespaces.isEmpty || scannedNamespaces.isEmpty || namespaces == scannedNamespaces
            let tableChanged = !namespaces.isEmpty && !callSessionNamespaces.isEmpty
                && namespaces != callSessionNamespaces
            if endpoint != callSessionEndpoint || tableChanged {
                if callSessionEndpoint != nil { callSession = MethodCallSession(postsToasts: false) }
                callSessionEndpoint = endpoint
                callSessionNamespaces = namespaces
            } else if callSessionNamespaces.isEmpty {
                callSessionNamespaces = namespaces
            }
            if !crawler.hasStarted || endpoint != scannedEndpoint || !sameTable {
                // Another server or a reordered namespace table: start over.
                var options = AddressSpaceCrawler.Options.stored
                if endpoint == scannedEndpoint, crawler.hasStarted {
                    options.root = crawler.options.root
                    options.rootName = crawler.options.rootName
                }
                startScan(options: options, kind: kind, endpoint: endpoint, namespaces: namespaces)
            } else {
                if scannedNamespaces.isEmpty { scannedNamespaces = namespaces }
                crawler.requireExpansion(expansion(adding: kind), browser: service)
                if crawler.stopReason == .interrupted || pausedForClosedWindows {
                    pausedForClosedWindows = false
                    crawler.resume(browser: service)
                }
                dataPoints.connectionRestored()
                methods.connectionRestored()
            }
        }
    }

    /// The server's address space changed after the scan started (model
    /// change events, own node management): the windows offer a rescan.
    nonisolated static func addressSpaceChanged(scanned: Int?, current: Int) -> Bool {
        guard let scanned else { return false }
        return current != scanned
    }

    var isAddressSpaceChanged: Bool {
        guard let viewModel, crawler.hasStarted else { return false }
        return Self.addressSpaceChanged(scanned: scannedGeneration, current: viewModel.addressSpaceGeneration)
    }

    /// Keeps the scan and hides the change notice until the next change.
    func dismissAddressSpaceChange() {
        scannedGeneration = viewModel?.addressSpaceGeneration
    }

    /// New scan (Rescan / Reload, or another root).
    func rescan(options: AddressSpaceCrawler.Options? = nil, from kind: ExplorerWindowKind) {
        guard let service, service.isConnected else { return }
        var next = options ?? crawler.options
        if options == nil {
            // Changed limits apply to the next scan.
            let stored = AddressSpaceCrawler.Options.stored
            next.maxNodes = stored.maxNodes
            next.maxDepth = stored.maxDepth
        }
        startScan(options: next, kind: kind, endpoint: service.endpointUrl, namespaces: viewModel?.namespaceArray ?? [])
    }

    /// Scan of the subtree below `root` (nil name: read its DisplayName).
    func scan(below root: OPCUANodeId, name: String? = nil, from kind: ExplorerWindowKind) async {
        guard let service, service.isConnected else { return }
        var options = AddressSpaceCrawler.Options.stored
        options.root = root
        if let name, !name.isEmpty {
            options.rootName = name
        } else if root == .objects {
            options.rootName = "Objects"
        } else if case .localizedText(let text)? = try? await service.readAttribute(4, of: root).value.typedValue,
                  !text.isEmpty {
            options.rootName = text
        } else {
            options.rootName = root.toString()
        }
        rescan(options: options, from: kind)
    }

    func resumeScan(extraNodes: Int = 0) {
        guard let service, service.isConnected else { return }
        pausedForClosedWindows = false
        crawler.resume(browser: service, extraNodes: extraNodes)
    }

    func retryFailedNodes(deeper: Int = 0) {
        guard let service, service.isConnected else { return }
        crawler.retryFailed(browser: service, deeper: deeper)
    }

    func stopScan() {
        pausedForClosedWindows = false
        crawler.cancel()
    }

    /// Connection removed from the pool.
    func close() {
        crawler.reset()
        dataPoints.reset()
        methods.reset()
    }

    private func expansion(adding kind: ExplorerWindowKind) -> Set<OPCUANodeClass> {
        openWindows.insert(kind)
        return openWindows.reduce(into: Set<OPCUANodeClass>()) { $0.formUnion($1.expandedClasses) }
    }

    private func startScan(options: AddressSpaceCrawler.Options, kind: ExplorerWindowKind,
                           endpoint: String?, namespaces: [String]) {
        guard let service else { return }
        pausedForClosedWindows = false
        if endpoint != scannedEndpoint {
            dataPoints.reset()
            methods.reset()
        }
        scannedEndpoint = endpoint
        scannedNamespaces = namespaces
        scannedGeneration = viewModel?.addressSpaceGeneration
        dataPoints.scanRestarted()
        methods.scanRestarted()
        crawler.start(options: options, expand: expansion(adding: kind), browser: service)
    }
}

/// Offered in both explorer windows when the server's address space changed
/// after their scan: the lists may miss new nodes or show deleted ones.
struct AddressSpaceChangedBanner: View {
    let context: ExplorerConnectionContext
    let kind: ExplorerWindowKind

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.md) {
            Image(systemName: "arrow.triangle.branch")
                .foregroundStyle(Color.statusWarning)
                .accessibilityHidden(true)
            Text("Address space changed on the server. The scan may be out of date.")
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button("Rescan") { context.rescan(from: kind) }
                .controlSize(.small)
                .help(Text("Scan the address space again"))
            Button {
                context.dismissAddressSpaceChange()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .help(Text("Keep the current scan"))
            .accessibilityLabel(Text("Dismiss address space change notice"))
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.sm)
        .background(Color.statusWarning.opacity(0.12))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.statusWarning.opacity(0.3)).frame(height: 1)
        }
        .accessibilityElement(children: .contain)
    }
}
