//
//  MonitorDropSupport.swift
//  OPC_player
//
//  Adding dragged or selected nodes to the Data Monitor: collect, confirm, progress, summary
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit
import os

/// Drop/bulk-add diagnostics (`log show --predicate 'category == "monitor-add"'`).
private let addLog = Logger(subsystem: "com.LucasAapps.iOPCPlayer", category: "monitor-add")

/// Flow for adding many nodes at once (browser context menu, monitor drop
/// target, Data Points). Objects/folders expand to all variables below them.
/// One coordinator per connection (`MonitorSessionStore.addCoordinator`), so
/// a running add on one server neither blocks nor shows up on another.
@MainActor
@Observable
final class MonitorAddCoordinator {
    /// Routes to the coordinator of the connection passed to `add`; kept for
    /// callers that predate per-connection coordinators. Its state accessors
    /// reflect the connection it routed to last; for the state of a given
    /// connection use `coordinator(for:)`.
    static let shared = MonitorAddCoordinator(isRouter: true)

    /// The coordinator of `viewModel`'s connection (progress, confirmation).
    static func coordinator(for viewModel: MainViewModel) -> MonitorAddCoordinator {
        viewModel.monitorStore.addCoordinator
    }

    /// Where the request started; progress and confirmation show there.
    enum Origin: Equatable, Sendable {
        case browser
        case monitor
        case panel
        case dataPoints
        case subscriptions
        /// Events view ("Monitor Source Variables").
        case events
    }

    struct PendingAdd: Equatable, Identifiable {
        let id = UUID()
        let requests: [MonitorRequest]
        let alreadyMonitored: Int
        let limitReached: Bool
    }

    enum Phase: Equatable {
        case idle
        case collecting(Origin)
        case confirming(Origin, PendingAdd)
        case adding(Origin, done: Int, total: Int)
    }

    /// Ask before adding more than this many data points.
    static let confirmationThreshold = 100
    /// Upper bound for one recursive collection.
    static let collectLimit = 2000
    /// Items per CreateMonitoredItems round when the server reports no limit;
    /// the service splits further by the server's MaxMonitoredItemsPerCall.
    static let defaultChunkSize = 500
    /// How long an add waits for a running restore before giving up.
    static let restoreWaitLimit: Duration = .seconds(60)

    /// Phase of this connection's add (the router forwards to the coordinator
    /// it routed to last, so older callers don't read a constant `.idle`).
    var phase: Phase {
        if isRouter { return routedViewModel.map { Self.coordinator(for: $0).phase } ?? .idle }
        return ownPhase
    }
    private var ownPhase: Phase = .idle
    /// Subscription the running add goes to (fixed once a restore is over).
    private(set) var targetSubscriptionId: UInt32?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private weak var viewModel: MainViewModel?
    /// Router only: the connection of the last routed request.
    @ObservationIgnored private weak var routedViewModel: MainViewModel?
    /// Bumped per operation, so a superseded task never touches `phase`.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let isRouter: Bool

    init() {
        isRouter = false
    }

    private init(isRouter: Bool) {
        self.isRouter = isRouter
    }

    /// Busy collecting or adding (a pending confirmation does not block).
    var isWorking: Bool {
        switch phase {
        case .collecting, .adding: return true
        case .idle, .confirming: return false
        }
    }

    func pending(for origin: Origin) -> PendingAdd? {
        if case .confirming(let o, let pending) = phase, o == origin { return pending }
        return nil
    }

    func showsProgress(for origin: Origin) -> Bool {
        switch phase {
        case .collecting(let o), .adding(let o, _, _): return o == origin
        case .idle, .confirming: return false
        }
    }

    // Flow

    /// Adds dragged or selected nodes; `subscriptionId` nil = the default
    /// target subscription of the connection.
    func add(_ nodes: [DraggableNodeInfo], from origin: Origin, using viewModel: MainViewModel,
             into subscriptionId: UInt32? = nil) {
        if isRouter {
            routedViewModel = viewModel
            Self.coordinator(for: viewModel).add(nodes, from: origin, using: viewModel, into: subscriptionId)
            return
        }
        addLog.notice("add \(nodes.count) node(s) from \(String(describing: origin), privacy: .public), phase \(String(describing: self.phase), privacy: .public)")
        guard !nodes.isEmpty, canStart(using: viewModel) else { return }
        self.viewModel = viewModel
        let remapSequence = viewModel.opcuaService.monitoredItemRemap?.sequence
        targetSubscriptionId = nil
        generation += 1
        let token = generation
        ownPhase = .collecting(origin)
        task = Task { [weak self] in
            // Before the duplicate check: items still being re-created would
            // otherwise not count as monitored and be added twice.
            await Self.waitForRestore(of: viewModel)
            let requests = await viewModel.collectVariables(from: nodes, limit: Self.collectLimit)
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.targetSubscriptionId = Self.resolveTarget(subscriptionId, remapSequence: remapSequence,
                                                           service: viewModel.opcuaService)
            self.collected(requests, origin: origin, viewModel: viewModel)
        }
    }

    /// Adds known variables directly (no recursive collection), with the same
    /// confirmation, progress and cancel as dropped nodes.
    func add(requests: [MonitorRequest], from origin: Origin, using viewModel: MainViewModel,
             into subscriptionId: UInt32? = nil) {
        if isRouter {
            routedViewModel = viewModel
            Self.coordinator(for: viewModel).add(requests: requests, from: origin, using: viewModel,
                                                 into: subscriptionId)
            return
        }
        guard !requests.isEmpty, canStart(using: viewModel) else { return }
        self.viewModel = viewModel
        let remapSequence = viewModel.opcuaService.monitoredItemRemap?.sequence
        generation += 1
        let token = generation
        let limited = Array(requests.prefix(Self.collectLimit))
        guard viewModel.monitorStore.isRestoring else {
            targetSubscriptionId = Self.resolveTarget(subscriptionId, remapSequence: remapSequence,
                                                      service: viewModel.opcuaService)
            collected(limited, origin: origin, viewModel: viewModel)
            return
        }
        targetSubscriptionId = nil
        ownPhase = .collecting(origin)
        task = Task { [weak self] in
            await Self.waitForRestore(of: viewModel)
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.targetSubscriptionId = Self.resolveTarget(subscriptionId, remapSequence: remapSequence,
                                                           service: viewModel.opcuaService)
            self.collected(limited, origin: origin, viewModel: viewModel)
        }
    }

    /// Target subscription once any restore is over. An explicit id from
    /// before a restore follows the remap (a new session may reuse old ids
    /// for other subscriptions); without one the current default applies.
    private static func resolveTarget(_ explicit: UInt32?, remapSequence: Int?,
                                      service: OPCUAService) -> UInt32? {
        guard let explicit else { return service.defaultSubscriptionId }
        let remap = service.monitoredItemRemap
        let mapped = remap.flatMap { $0.sequence != remapSequence ? $0 : nil }
        return resolveTarget(explicit, remap: mapped,
                             liveSubscriptionIds: Set(service.subscriptions.map(\.id)),
                             defaultId: service.defaultSubscriptionId)
    }

    /// `remap`: published while the add waited (nil when none was). A target
    /// that no longer exists falls back to the default subscription.
    static func resolveTarget(_ explicit: UInt32, remap: MonitoredItemRemap?,
                              liveSubscriptionIds: Set<UInt32>, defaultId: UInt32?) -> UInt32? {
        let id = remap?.mapSubscription(explicit) ?? explicit
        return liveSubscriptionIds.contains(id) ? id : defaultId
    }

    /// Waits (bounded) while the service re-creates subscriptions.
    private static func waitForRestore(of viewModel: MainViewModel) async {
        let deadline = ContinuousClock.now + restoreWaitLimit
        while viewModel.monitorStore.isRestoring, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private func canStart(using viewModel: MainViewModel) -> Bool {
        guard viewModel.isConnected else {
            if viewModel.isReconnecting {
                ToastManager.shared.warning(String(localized: "Reconnecting"),
                                            message: String(localized: "Data points can be added again once the connection is back."))
            } else {
                ToastManager.shared.warning(String(localized: "Not Connected"),
                                            message: String(localized: "Connect to a server to monitor data."))
            }
            return false
        }
        guard !isWorking else {
            ToastManager.shared.info(String(localized: "Still adding data points"),
                                     message: String(localized: "Wait until the current operation has finished."))
            return false
        }
        return true
    }

    func confirm() {
        if isRouter {
            routedViewModel.map { Self.coordinator(for: $0).confirm() }
            return
        }
        guard case .confirming(let origin, let pending) = phase, let viewModel else {
            ownPhase = .idle
            return
        }
        start(pending.requests, alreadyMonitored: pending.alreadyMonitored, origin: origin, viewModel: viewModel)
    }

    /// Cancels collecting/adding or discards a pending confirmation.
    func cancel() {
        if isRouter {
            routedViewModel.map { Self.coordinator(for: $0).cancel() }
            return
        }
        task?.cancel()
        switch phase {
        case .confirming, .collecting:
            generation += 1
            task = nil
            ownPhase = .idle
        case .adding, .idle:
            // Adding finishes its current chunk and reports the partial result.
            break
        }
    }

    private func collected(_ requests: [MonitorRequest], origin: Origin, viewModel: MainViewModel) {
        addLog.notice("collected \(requests.count) variable(s)")
        guard !requests.isEmpty else {
            ownPhase = .idle
            ToastManager.shared.info(String(localized: "No data points found"),
                                     message: String(localized: "The selected nodes contain no variables."))
            return
        }
        // Duplicates count per target subscription: one node may run at two rates.
        let known = targetSubscriptionId.map { viewModel.monitoredNodeIds(in: $0) }
            ?? viewModel.opcuaService.subscriptions.first.map { viewModel.monitoredNodeIds(in: $0.id) } ?? []
        let fresh = requests.filter { !known.contains($0.nodeId.toString()) }
        let alreadyMonitored = requests.count - fresh.count
        guard !fresh.isEmpty else {
            ownPhase = .idle
            ToastManager.shared.info(String(localized: "Already monitored"),
                                     message: String(localized: "All \(requests.count) data points are already in the Data Monitor."))
            return
        }
        if fresh.count > Self.confirmationThreshold {
            ownPhase = .confirming(origin, PendingAdd(requests: fresh, alreadyMonitored: alreadyMonitored,
                                                   limitReached: requests.count >= Self.collectLimit))
        } else {
            start(fresh, alreadyMonitored: alreadyMonitored, origin: origin, viewModel: viewModel)
        }
    }

    private func start(_ requests: [MonitorRequest], alreadyMonitored: Int, origin: Origin, viewModel: MainViewModel) {
        generation += 1
        let token = generation
        let target = targetSubscriptionId
        let serverLimit = Int(viewModel.serverCapabilities.operationLimits.maxMonitoredItemsPerCall)
        let chunkSize = serverLimit > 0 ? min(serverLimit, Self.defaultChunkSize) : Self.defaultChunkSize
        ownPhase = .adding(origin, done: 0, total: requests.count)
        task = Task { [weak self] in
            var total = BulkMonitorResult()
            total.skipped = alreadyMonitored
            var processed = 0
            var cancelled = false
            // One CreateMonitoredItems round per chunk keeps the progress
            // current and allows cancelling between rounds.
            for start in stride(from: 0, to: requests.count, by: chunkSize) {
                if Task.isCancelled {
                    cancelled = true
                    break
                }
                let chunk = Array(requests[start..<min(start + chunkSize, requests.count)])
                let result = await viewModel.monitorNodes(chunk, in: target)
                total.added += result.added
                total.skipped += result.skipped
                total.failed += result.failed
                processed += chunk.count
                if let self, self.generation == token {
                    self.ownPhase = .adding(origin, done: processed, total: requests.count)
                }
            }
            guard let self, self.generation == token else { return }
            self.ownPhase = .idle
            self.task = nil
            self.targetSubscriptionId = nil
            Self.report(total, requested: requests.count, cancelled: cancelled)
        }
    }

    private static func report(_ result: BulkMonitorResult, requested: Int, cancelled: Bool) {
        addLog.notice("added \(result.added), skipped \(result.skipped), failed \(result.failed.count) of \(requested)")
        var details: [String] = []
        if result.skipped > 0 {
            details.append(String(localized: "\(result.skipped) already monitored"))
        }
        if !result.failed.isEmpty {
            let names = result.failed.prefix(3).joined(separator: ", ")
            details.append(result.failed.count > 3
                ? String(localized: "\(result.failed.count) failed (\(names), …)")
                : String(localized: "\(result.failed.count) failed (\(names))"))
        }
        let message = details.isEmpty ? nil : details.joined(separator: " · ")
        if cancelled {
            ToastManager.shared.warning(String(localized: "Cancelled after adding \(result.added) of \(requested) data points"),
                                        message: message)
        } else if result.failed.isEmpty {
            ToastManager.shared.success(String(localized: "Added \(result.added) data points to the Data Monitor"),
                                        message: message)
        } else if result.added == 0 {
            ToastManager.shared.error(String(localized: "Could not add data points"), message: message)
        } else {
            ToastManager.shared.warning(String(localized: "Added \(result.added) of \(requested) data points"),
                                        message: message)
        }
    }
}

// Progress and confirmation UI

extension View {
    /// Shows progress and the large-add confirmation of MonitorAddCoordinator
    /// for requests started from `origin`.
    func monitorAddFlow(_ origin: MonitorAddCoordinator.Origin) -> some View {
        modifier(MonitorAddFlowModifier(origin: origin))
    }

    /// Accepts dragged nodes and adds them (objects recursively) to the monitor.
    func monitorNodeDropTarget(viewModel: MainViewModel,
                               origin: MonitorAddCoordinator.Origin = .monitor) -> some View {
        modifier(MonitorDropTargetModifier(viewModel: viewModel, origin: origin, subscriptionId: nil))
    }

    /// Drop target that adds to one subscription (rows of the Subscriptions view).
    func monitorNodeDropTarget(viewModel: MainViewModel, origin: MonitorAddCoordinator.Origin,
                               subscriptionId: UInt32) -> some View {
        modifier(MonitorDropTargetModifier(viewModel: viewModel, origin: origin, subscriptionId: subscriptionId))
    }
}

private struct MonitorAddFlowModifier: ViewModifier {
    let origin: MonitorAddCoordinator.Origin
    @Environment(MainViewModel.self) private var viewModel
    @Environment(ConnectionPool.self) private var pool: ConnectionPool?
    private var coordinator: MonitorAddCoordinator { viewModel.monitorStore.addCoordinator }

    /// Named only when several servers are open.
    private var serverName: String? {
        (pool?.connections.count ?? 0) > 1 ? viewModel.connectionDisplayName : nil
    }

    func body(content: Content) -> some View {
        let pending = coordinator.pending(for: origin)
        content
            .overlay(alignment: .bottom) {
                if coordinator.showsProgress(for: origin) {
                    MonitorAddProgressBanner(phase: coordinator.phase, serverName: serverName) {
                        coordinator.cancel()
                    }
                    .padding(DesignTokens.Spacing.md)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(DesignTokens.Animation.fast, value: coordinator.showsProgress(for: origin))
            // Buttons drive the state; a dialog dismissed otherwise is replaced
            // by the next request, so the setter can stay a no-op.
            .confirmationDialog(
                Text("Add \(pending?.requests.count ?? 0) data points to the Data Monitor?"),
                isPresented: Binding(get: { pending != nil }, set: { _ in }),
                titleVisibility: .visible,
                presenting: pending
            ) { pending in
                Button("Add \(pending.requests.count) Data Points") {
                    coordinator.confirm()
                }
                .keyboardShortcut(.defaultAction)
                Button("Cancel", role: .cancel) {
                    coordinator.cancel()
                }
            } message: { pending in
                if pending.limitReached {
                    Text("The collection stopped at \(MonitorAddCoordinator.collectLimit) data points. Many items can slow down the server and this app.")
                } else {
                    Text("Many items can slow down the server and this app.")
                }
            }
    }
}

/// Floating progress capsule with a cancel button.
struct MonitorAddProgressBanner: View {
    let phase: MonitorAddCoordinator.Phase
    var serverName: String? = nil
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if let serverName {
                Text(verbatim: serverName)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
            }
            switch phase {
            case .adding(_, let done, let total) where total > 0:
                ProgressView(value: Double(done), total: Double(total))
                    .progressViewStyle(.circular)
                    .controlSize(.small)
                Text("Adding data points… \(done) of \(total)")
                    .font(.callout)
                    .monospacedDigit()
            default:
                ProgressView()
                    .controlSize(.small)
                Text("Collecting data points…")
                    .font(.callout)
            }
            Button("Cancel", action: onCancel)
                .controlSize(.small)
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.sm)
        .liquidGlassBackground(.card, in: Capsule())
        .accessibilityElement(children: .contain)
    }
}

/// Drop target with a visible highlight while nodes hover over it. With ⌥
/// held, a drop on the general target asks which subscription gets the nodes.
private struct MonitorDropTargetModifier: ViewModifier {
    let viewModel: MainViewModel
    let origin: MonitorAddCoordinator.Origin
    let subscriptionId: UInt32?
    @State private var isTargeted = false
    /// Nodes of an ⌥-drop waiting for the target choice.
    @State private var optionDrop: OptionDrop?

    struct OptionDrop: Identifiable {
        let id = UUID()
        let nodes: [DraggableNodeInfo]
        let choices: [OPCUASubscription]
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                if isTargeted {
                    MonitorDropHighlight()
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .animation(DesignTokens.Animation.fast, value: isTargeted)
            .onDrop(of: NodeDragPayload.types, isTargeted: $isTargeted) { providers in
                addLog.notice("drop: \(providers.count) provider(s), connected \(viewModel.isConnected)")
                guard viewModel.isConnected else { return false }
                // Read at drop time: the flag is gone once the payload loaded.
                let asksForTarget = subscriptionId == nil && NSEvent.modifierFlags.contains(.option)
                return NodeDragPayload.load(providers) { items in
                    let nodes = BrowserTree.uniqued(items)
                    addLog.notice("drop: decoded \(nodes.count) node(s)")
                    guard !nodes.isEmpty else { return }
                    let choices = viewModel.opcuaService.subscriptions.filter { $0.lostReason == nil }
                    if asksForTarget, choices.count > 1 {
                        optionDrop = OptionDrop(nodes: nodes, choices: choices)
                        return
                    }
                    viewModel.monitorStore.addCoordinator.add(nodes, from: origin, using: viewModel,
                                                              into: subscriptionId)
                }
            }
            .confirmationDialog(Text("Add to Which Subscription?"),
                                isPresented: Binding(get: { optionDrop != nil }, set: { if !$0 { optionDrop = nil } }),
                                titleVisibility: .visible, presenting: optionDrop) { drop in
                ForEach(drop.choices) { subscription in
                    Button(MonitorSubscriptionText.title(subscription,
                                                         isTarget: subscription.id == viewModel.opcuaService.defaultSubscriptionId)) {
                        viewModel.monitorStore.addCoordinator.add(drop.nodes, from: origin, using: viewModel,
                                                                  into: subscription.id)
                        optionDrop = nil
                    }
                }
                Button("Cancel", role: .cancel) { optionDrop = nil }
            } message: { drop in
                Text("\(drop.nodes.count) dropped nodes. Without ⌥ they go to the target subscription.")
            }
    }
}

private struct MonitorDropHighlight: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg)
                .fill(Color.accentColor.opacity(0.08))
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg)
                .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
            Label("Drop to Add to Data Monitor", systemImage: "plus.rectangle.on.rectangle")
                .font(.headline)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.sm)
                .liquidGlassBackground(.card, in: Capsule())
        }
        .padding(DesignTokens.Spacing.sm)
        .accessibilityHidden(true)
    }
}
