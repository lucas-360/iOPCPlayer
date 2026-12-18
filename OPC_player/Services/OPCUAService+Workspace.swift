//
//  OPCUAService+Workspace.swift
//  OPC_player
//
//  Workspace snapshot from the subscription plan, and applying a workspace
//  with the service's bulk create calls (one CreateMonitoredItems request
//  per server chunk, not one per item)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

/// What applying a workspace server did.
nonisolated struct WorkspaceApplyReport: Sendable, Equatable {
    var created = 0
    var subscriptionsCreated = 0
    /// Already monitored on the connection, not created twice.
    var skipped = 0
    var eventMonitorRestored = false
    var issues: [WorkspaceIssue] = []

    var hasProblems: Bool { !issues.isEmpty }
}

extension OPCUAService {
    /// The plan as a workspace server: requested parameters (not the revised
    /// ones), items still waiting to be restored included, node ids with
    /// their namespace URI.
    func workspaceSnapshot(connection: WorkspaceConnection, eventMonitor: WorkspaceEventMonitor?,
                           now: Date = .now) -> WorkspaceServer {
        let namespaces = namespaceArray
        var subscriptions: [WorkspaceSubscription] = []
        var defaultIndex: Int?
        for (index, spec) in plan.enumerated() {
            if let target = defaultSubscriptionId, spec.liveId == target { defaultIndex = index }
            let items = spec.items.map { item in
                WorkspaceItem(nodeId: WorkspaceNodeResolver.text(for: item.nodeId, namespaces: namespaces,
                                                                 missingUri: item.missingNamespaceUri),
                              displayName: item.displayName, samplingInterval: item.samplingInterval,
                              queueSize: item.queueSize, discardOldest: item.discardOldest, filter: item.filter,
                              monitoringMode: WorkspaceItem.MonitoringMode(item.mode))
            }
            subscriptions.append(WorkspaceSubscription(
                publishingInterval: spec.publishingInterval, lifetimeCount: spec.lifetimeCount,
                maxKeepAliveCount: spec.maxKeepAliveCount, maxNotificationsPerPublish: spec.maxNotificationsPerPublish,
                priority: spec.priority, publishingEnabled: spec.publishingEnabled, items: items))
        }
        let logged = loggedNodeIds.sorted().compactMap { OPCUANodeId.parse($0) }
            .map { $0.expandedString(namespaces: namespaces) }
        return WorkspaceServer(connection: connection, namespaceUris: namespaces, subscriptions: subscriptions,
                               defaultSubscriptionIndex: defaultIndex, eventMonitor: eventMonitor,
                               loggedNodes: logged, savedAt: now)
    }

    /// Creates the plan's subscriptions and items (bulk per subscription) and
    /// marks its logged nodes. The event monitor is the view model's job.
    /// A lost connection stops early; the rest is reported as failed.
    func applyWorkspace(_ workspace: WorkspaceApplyPlan) async -> WorkspaceApplyReport {
        var report = WorkspaceApplyReport(skipped: workspace.skippedCount, issues: workspace.issues)
        let namespaces = namespaceArray
        func fail(_ requests: ArraySlice<MonitoredItemRequest>, _ reason: String) {
            report.issues += requests.map {
                WorkspaceIssue(name: $0.displayName, nodeId: $0.nodeId.expandedString(namespaces: namespaces),
                               reason: .rejected(reason))
            }
        }
        for (position, subscription) in workspace.subscriptions.enumerated() {
            guard !Task.isCancelled, isConnected else {
                let reason = String(localized: "Not connected")
                for rest in workspace.subscriptions[position...] { fail(rest.requests[...], reason) }
                break
            }
            let settings = subscription.settings
            let subscriptionId: UInt32
            do {
                subscriptionId = try await createSubscription(
                    publishingInterval: settings.publishingInterval, lifetimeCount: settings.lifetimeCount,
                    maxKeepAliveCount: settings.maxKeepAliveCount,
                    maxNotificationsPerPublish: settings.maxNotificationsPerPublish,
                    priority: settings.priority, publishingEnabled: settings.publishingEnabled)
                report.subscriptionsCreated += 1
            } catch {
                fail(subscription.requests[...], error.localizedDescription)
                continue
            }
            if subscription.isDefault { defaultSubscriptionId = subscriptionId }
            guard !subscription.requests.isEmpty else { continue }
            do {
                let outcomes = try await createMonitoredItems(subscription.requests, subscriptionId: subscriptionId)
                for (request, outcome) in zip(subscription.requests, outcomes) {
                    switch outcome {
                    case .success: report.created += 1
                    case .failure(let error): fail([request], error.localizedDescription)
                    }
                }
            } catch {
                fail(subscription.requests[...], error.localizedDescription)
            }
        }
        if isConnected, !workspace.loggedNodes.isEmpty {
            setLogging(true, for: workspace.loggedNodes)
        }
        return report
    }
}

// View model level

/// Snapshot and apply on one connection, event monitor included.
@MainActor
enum WorkspaceApplier {
    /// Connection settings of the view model (no password).
    static func connection(for viewModel: MainViewModel) -> WorkspaceConnection {
        let config = viewModel.configuration
        let mode: WorkspaceConnection.SecurityMode? = switch config.securityMode {
        case .none: WorkspaceConnection.SecurityMode.none
        case .sign: .sign
        case .signAndEncrypt: .signAndEncrypt
        case .invalid: nil
        }
        let auth: WorkspaceConnection.Authentication = switch config.authType {
        case .anonymous: .anonymous
        case .userPassword: .userPassword
        case .certificate: .certificate
        }
        let url = viewModel.serverUrl
        var connection = WorkspaceConnection(
            url: url, securityMode: mode, securityPolicyUri: config.securityPolicy, authentication: auth,
            username: config.authType == .userPassword && !config.username.isEmpty ? config.username : nil,
            readOnly: viewModel.isReadOnly, alias: ServerAliasStore.shared.alias(for: url))
        connection.reverseConnect = viewModel.opcuaService.reverseParameters != nil
        return connection
    }

    static func eventMonitor(of viewModel: MainViewModel) -> WorkspaceEventMonitor? {
        guard let config = viewModel.subscriptionViewModel.eventMonitor?.config else { return nil }
        let namespaces = viewModel.opcuaService.namespaceArray
        return WorkspaceEventMonitor(
            notifier: config.notifier.expandedString(namespaces: namespaces), notifierName: config.notifierName,
            eventType: config.eventType.nodeId.expandedString(namespaces: namespaces),
            eventTypeName: config.eventType.name, fields: config.fields.sorted(),
            severityFilterEnabled: config.severityFilterEnabled, severityOperator: config.severityOperator,
            severityThreshold: config.severityThreshold)
    }

    static func snapshot(of viewModel: MainViewModel, now: Date = .now) -> WorkspaceServer {
        viewModel.opcuaService.workspaceSnapshot(connection: connection(for: viewModel),
                                                 eventMonitor: eventMonitor(of: viewModel), now: now)
    }

    /// Adds the server's items to the connection: nodes it monitors already
    /// are skipped, unknown namespaces are reported per item.
    static func apply(_ server: WorkspaceServer, to viewModel: MainViewModel) async -> WorkspaceApplyReport {
        let service = viewModel.opcuaService
        guard service.isConnected else {
            return WorkspaceApplyReport(issues: [WorkspaceIssue(name: viewModel.connectionDisplayName,
                                                                nodeId: server.connection.url,
                                                                reason: .rejected(String(localized: "Not connected")))])
        }
        let existing = Set(service.subscriptions.flatMap(\.monitoredItems).map { $0.nodeId.toString() })
        let plan = WorkspaceApplyPlan.make(from: server, namespaces: service.namespaceArray,
                                           alreadyMonitored: existing, keepsEmptySubscriptions: service.plan.isEmpty)
        var report = await service.applyWorkspace(plan)

        let events = viewModel.subscriptionViewModel
        if plan.eventMonitor != nil, events.eventMonitor != nil {
            // One event monitor per connection: the running one is kept.
            report.issues.append(WorkspaceIssue(name: String(localized: "Event monitor"), nodeId: server.eventMonitor?.notifier ?? "",
                                                reason: .rejected(String(localized: "Not restored: an event monitor is already running"))))
        } else if let monitor = plan.eventMonitor, service.isConnected {
            var config = EventMonitorConfig()
            config.notifier = monitor.notifier
            config.notifierName = monitor.notifierName
            config.eventType = EventTypeInfo(nodeId: monitor.eventType, name: monitor.eventTypeName)
            config.fields = monitor.fields
            config.severityFilterEnabled = monitor.severityFilterEnabled
            config.severityOperator = monitor.severityOperator
            config.severityThreshold = monitor.severityThreshold
            events.eventMonitorDraft = config
            if await events.applyEventMonitor(refreshConditions: true) {
                report.eventMonitorRestored = true
            } else {
                report.issues.append(WorkspaceIssue(name: String(localized: "Event monitor"), nodeId: server.eventMonitor?.notifier ?? "",
                                                    reason: .rejected(String(localized: "Could not be started"))))
            }
        }
        return report
    }

    /// One toast per applied server; the first problems are listed.
    static func post(_ report: WorkspaceApplyReport, serverName: String) {
        var parts = [String(localized: "\(report.created) items restored")]
        if report.skipped > 0 { parts.append(String(localized: "\(report.skipped) already monitored")) }
        if report.eventMonitorRestored { parts.append(String(localized: "event monitor started")) }
        guard report.hasProblems else {
            ToastManager.shared.success(String(localized: "Workspace restored on \(serverName)"),
                                        message: parts.joined(separator: ", "))
            return
        }
        parts.append(String(localized: "\(report.issues.count) failed"))
        let first = report.issues.prefix(5).map(\.message).joined(separator: "\n")
        ToastManager.shared.warning(String(localized: "Workspace partly restored on \(serverName)"),
                                    message: parts.joined(separator: ", ") + "\n" + first)
    }
}
