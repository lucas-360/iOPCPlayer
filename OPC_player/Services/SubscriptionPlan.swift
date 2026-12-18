//
//  SubscriptionPlan.swift
//  OPC_player
//
//  What the user set up (subscriptions, monitored items, event monitors),
//  independent of the server ids of the current session
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

/// One monitored item as the user requested it. The requested sampling
/// interval and queue size are kept (not the revised ones), so repeated
/// reconnects never drift.
nonisolated struct MonitoredItemSpec: Sendable, Equatable {
    let localId: UUID
    var nodeId: OPCUANodeId
    var displayName: String
    var samplingInterval: Double
    var queueSize: UInt32
    var discardOldest: Bool
    var filter: OPCUADataChangeFilter
    var mode: OPCMonitoringMode

    /// Ids on the current session; nil while the item waits to be (re)created.
    var liveKey: OPCUAMonitoredItem.Key?
    var clientHandle: UInt32?
    var revisedSamplingInterval: Double?
    var revisedQueueSize: UInt32?
    /// Key the UI last saw, the source of the next remap. Cleared when the
    /// UI was told the item is gone, so a recycled id is never remapped.
    var publishedKey: OPCUAMonitoredItem.Key?
    var lastError: String?
    var failedAttempts = 0
    /// The node's namespace is not on the server any more; its index is
    /// stale until the URI shows up again.
    var missingNamespaceUri: String?

    init(localId: UUID = UUID(), nodeId: OPCUANodeId, displayName: String, samplingInterval: Double,
         queueSize: UInt32, discardOldest: Bool = true, filter: OPCUADataChangeFilter = .default,
         mode: OPCMonitoringMode = .reporting) {
        self.localId = localId
        self.nodeId = nodeId
        self.displayName = displayName
        self.samplingInterval = samplingInterval
        self.queueSize = queueSize
        self.discardOldest = discardOldest
        self.filter = filter
        self.mode = mode
    }

    /// Waiting and still worth an automatic attempt.
    func isRetryable(below maxAttempts: Int) -> Bool {
        liveKey == nil && failedAttempts < maxAttempts && missingNamespaceUri == nil
    }
}

/// An event monitor (EventNotifier item with its filter).
nonisolated struct EventMonitorSpec: Sendable, Equatable {
    let localId: UUID
    var nodeId: OPCUANodeId
    var samplingInterval: Double
    var queueSize: UInt32
    var ofType: OPCUANodeId?
    var selectFields: [String]?
    var whereField: String?
    var whereOp: Int32
    var whereValue: String?

    var liveKey: OPCUAMonitoredItem.Key?
    var revisedQueueSize: UInt32?
    var publishedKey: OPCUAMonitoredItem.Key?
    var lastError: String?
    var failedAttempts = 0
    /// Namespace of the OfType filter that is not on the server any more.
    var missingNamespaceUri: String?

    init(localId: UUID = UUID(), nodeId: OPCUANodeId, samplingInterval: Double, queueSize: UInt32,
         ofType: OPCUANodeId?, selectFields: [String]?, whereField: String?, whereOp: Int32, whereValue: String?) {
        self.localId = localId
        self.nodeId = nodeId
        self.samplingInterval = samplingInterval
        self.queueSize = queueSize
        self.ofType = ofType
        self.selectFields = selectFields
        self.whereField = whereField
        self.whereOp = whereOp
        self.whereValue = whereValue
    }

    /// Waiting and still worth an automatic attempt.
    func isRetryable(below maxAttempts: Int) -> Bool {
        liveKey == nil && failedAttempts < maxAttempts && missingNamespaceUri == nil
    }
}

/// A subscription with its requested parameters and its items.
nonisolated struct SubscriptionSpec: Sendable, Equatable {
    let localId: UUID
    var publishingInterval: Double
    var lifetimeCount: UInt32
    var maxKeepAliveCount: UInt32
    var maxNotificationsPerPublish: UInt32
    var priority: UInt8
    var publishingEnabled: Bool
    var items: [MonitoredItemSpec] = []
    var eventMonitors: [EventMonitorSpec] = []

    var liveId: UInt32?
    var revisedPublishingInterval: Double?
    var revisedLifetimeCount: UInt32?
    var revisedMaxKeepAliveCount: UInt32?
    var publishedId: UInt32?
    /// Why the server dropped it, until it is live again.
    var lostReason: String?
    var lastError: String?
    var failedAttempts = 0

    init(localId: UUID = UUID(), publishingInterval: Double, lifetimeCount: UInt32, maxKeepAliveCount: UInt32,
         maxNotificationsPerPublish: UInt32, priority: UInt8, publishingEnabled: Bool) {
        self.localId = localId
        self.publishingInterval = publishingInterval
        self.lifetimeCount = lifetimeCount
        self.maxKeepAliveCount = maxKeepAliveCount
        self.maxNotificationsPerPublish = maxNotificationsPerPublish
        self.priority = priority
        self.publishingEnabled = publishingEnabled
    }

    /// Everything on the server belongs to the previous session.
    mutating func forgetSession() {
        liveId = nil
        for i in items.indices {
            items[i].liveKey = nil
            items[i].clientHandle = nil
        }
        for i in eventMonitors.indices { eventMonitors[i].liveKey = nil }
    }
}

/// Something of the plan that is not live on the server yet.
nonisolated struct PendingRestoreItem: Identifiable, Sendable, Equatable {
    enum Kind: Sendable, Equatable { case subscription, monitoredItem, eventMonitor }
    let id: UUID
    let kind: Kind
    let displayName: String
    let nodeId: OPCUANodeId?
    let lastError: String?
    let attempts: Int
    /// Automatic retries stopped; the next new session or `retryPendingRestore()` tries again.
    let isGivenUp: Bool
}

/// Old -> new server ids after a restore, published so view state keyed by
/// `OPCUAMonitoredItem.Key` (selection, dashboard focus, pause snapshots)
/// follows its item.
nonisolated struct MonitoredItemRemap: Sendable, Equatable {
    /// Bumped per published remap.
    let sequence: Int
    var subscriptions: [UInt32: UInt32] = [:]
    var items: [OPCUAMonitoredItem.Key: OPCUAMonitoredItem.Key] = [:]
    /// Keys whose item is not live any more (pending or gone): drop them.
    var removed: Set<OPCUAMonitoredItem.Key> = []

    var isEmpty: Bool { subscriptions.isEmpty && items.isEmpty && removed.isEmpty }

    /// New key, nil when the item is gone, `key` itself when unaffected.
    /// Apply once per key: old and new keys may overlap (recycled ids).
    func map(_ key: OPCUAMonitoredItem.Key) -> OPCUAMonitoredItem.Key? {
        if let mapped = items[key] { return mapped }
        return removed.contains(key) ? nil : key
    }

    func map(_ keys: Set<OPCUAMonitoredItem.Key>) -> Set<OPCUAMonitoredItem.Key> {
        Set(keys.compactMap { map($0) })
    }

    func mapSubscription(_ id: UInt32) -> UInt32 {
        subscriptions[id] ?? id
    }
}

/// Namespace indices are per session: a restarted server may load its
/// namespaces in another order. Node ids are moved by namespace URI.
nonisolated enum NamespaceRemap {
    /// Index changes from `old` to `new` (nil value: the URI is gone), or nil
    /// when nothing changed or either table is unknown. ns=0 never moves.
    static func table(old: [String], new: [String]) -> [UInt16: UInt16?]? {
        guard !old.isEmpty, !new.isEmpty else { return nil }
        var table: [UInt16: UInt16?] = [:]
        for (index, uri) in old.enumerated().dropFirst() {
            guard let oldIndex = UInt16(exactly: index) else { break }
            let newIndex = new.firstIndex(of: uri).flatMap { UInt16(exactly: $0) }
            if newIndex != oldIndex { table[oldIndex] = .some(newIndex) }
        }
        return table.isEmpty ? nil : table
    }

    /// The node id in the new table; nil when its namespace is gone.
    static func remap(_ nodeId: OPCUANodeId, with table: [UInt16: UInt16?]) -> OPCUANodeId? {
        guard let entry = table[nodeId.namespaceIndex] else { return nodeId }
        return entry.map { nodeId.withNamespaceIndex($0) }
    }

    /// Event field keys such as "7:Custom/7:Id"; nil when a namespace is gone.
    static func remapFieldKey(_ key: String, with table: [UInt16: UInt16?]) -> String? {
        var segments: [String] = []
        for segment in key.split(separator: "/", omittingEmptySubsequences: false) {
            guard let colon = segment.firstIndex(of: ":"), let index = UInt16(segment[..<colon]) else {
                segments.append(String(segment))
                continue
            }
            guard let entry = table[index] else {
                segments.append(String(segment))
                continue
            }
            guard let newIndex = entry else { return nil }
            segments.append("\(newIndex)" + segment[colon...])
        }
        return segments.joined(separator: "/")
    }
}

extension OPCUAStatusCode {
    /// Statuses that mean "no session right now": a restore stops and keeps
    /// what it has not done for the next session instead of dropping it.
    nonisolated var isConnectionLoss: Bool {
        switch code & 0xFFFF_0000 {
        case 0x800D0000,   // BadServerNotConnected
             0x80250000,   // BadSessionIdInvalid
             0x80260000,   // BadSessionClosed
             0x80AE0000,   // BadConnectionClosed
             0x80AD0000,   // BadDisconnect
             0x80860000,   // BadSecureChannelClosed
             0x80220000:   // BadSecureChannelIdInvalid
            return true
        default:
            return false
        }
    }
}
