//
//  MonitorSessionStore.swift
//  OPC_player
//
//  Data Monitor state of one connection: throttled item list, trends, pause, add flow and event log
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import Combine

/// Lives longer than the monitor views (which are recreated on every tab
/// switch and when moving between windows), so trends and the paused state
/// survive both. One per server connection (owned by MainViewModel).
///
/// The service republishes every subscription on each data batch. The store
/// takes those publishes cheaply (no per-item work) and hands the views a
/// copy at most every `refreshInterval`; trends record every sample anyway.
@MainActor
@Observable
final class MonitorSessionStore {
    /// Live items of all subscriptions, refreshed at most every `refreshInterval`.
    private(set) var items: [OPCUAMonitoredItem] = []
    /// Non-nil freezes values and trends until resumed; sampling goes on.
    private(set) var pausedSnapshot: [OPCUAMonitoredItem]?
    private(set) var pausedAt: Date?
    /// Bumped when items are added, removed or re-created.
    private(set) var structureRevision = 0
    /// Bumped (throttled) when trends got new samples.
    private(set) var trendRevision = 0
    /// The service re-creates subscriptions after a reconnect.
    private(set) var isRestoring = false
    /// Monitored items waiting to be re-created.
    private(set) var pendingItemCount = 0

    var isPaused: Bool { pausedSnapshot != nil }

    /// Bulk adds of this connection (progress, confirmation, cancel).
    let addCoordinator = MonitorAddCoordinator()
    /// Event log of this connection, independent of the data-change log size.
    let eventLog = EventLogStore()

    @ObservationIgnored private weak var service: OPCUAService?
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private let refreshInterval: Duration
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var latestSubscriptions: [OPCUASubscription] = []
    @ObservationIgnored private var structureSignature: [UInt64] = []
    @ObservationIgnored private var structureDirty = false
    @ObservationIgnored private var valuesDirty = false
    @ObservationIgnored private var trendsDirty = false
    @ObservationIgnored private var itemIndex: [OPCUAMonitoredItem.Key: Int] = [:]
    @ObservationIgnored private var pausedIndex: [OPCUAMonitoredItem.Key: Int] = [:]
    @ObservationIgnored private var pendingNodeKeys: Set<String> = []

    /// Samples per monitored item: the same node in two subscriptions (two
    /// sampling rates) has two trends.
    @ObservationIgnored private var trends: [TrendKey: MonitorTrendBuffer] = [:]
    /// Trends as they were when paused.
    @ObservationIgnored private var pausedTrends: [TrendKey: MonitorTrendBuffer]?
    /// Node of each item key seen, so a trend can be parked by node.
    @ObservationIgnored private var trendNodes: [OPCUAMonitoredItem.Key: String] = [:]
    @ObservationIgnored private var lastRetentionSweep = Date.distantPast
    @ObservationIgnored private var capacityPerItem = MonitorTrendBuffer.defaultCapacity

    /// "Last Update" order; refreshed during render.
    @ObservationIgnored private var updateOrder: [OPCUAMonitoredItem.Key: Int] = [:]
    @ObservationIgnored private var updateOrderDate = Date.distantPast
    @ObservationIgnored private var updateOrderAscending = true
    @ObservationIgnored private var orderCache: OrderCache?

    /// Where a trend is kept: under its item, or under its node while the
    /// item has no key (changes without an item key, an item waiting to be
    /// re-created). A parked node trend is taken over by the next live item
    /// of that node without a trend of its own.
    enum TrendKey: Hashable {
        case item(OPCUAMonitoredItem.Key)
        case node(String)
    }

    private struct OrderCache {
        let search: String
        let sortKey: MonitorSortKey
        let ascending: Bool
        let structureRevision: Int
        let paused: Bool
        let keys: [OPCUAMonitoredItem.Key]
    }

    /// Total samples kept across all items (~32 MB).
    static let sampleBudget = 2_000_000

    /// `refreshInterval: .zero` publishes synchronously (tests).
    init(refreshInterval: Duration = .milliseconds(250)) {
        self.refreshInterval = refreshInterval
    }

    // Attaching

    /// Start collecting from `service`; repeated calls are no-ops.
    func attach(to service: OPCUAService) {
        guard self.service !== service else { return }
        cancellables.removeAll()
        self.service = service
        eventLog.attach(to: service)
        // Every publish batch is processed (an onChange would coalesce batches).
        // dropFirst() skips the @Published replay of the last batch.
        service.$latestDataChanges
            .dropFirst()
            .sink { [weak self] batch in self?.ingest(batch) }
            .store(in: &cancellables)
        // Published before `subscriptions` changes after a restore.
        service.$monitoredItemRemap
            .compactMap { $0 }
            .sink { [weak self] remap in self?.apply(remap) }
            .store(in: &cancellables)
        service.$subscriptions
            .sink { [weak self] subscriptions in self?.subscriptionsChanged(subscriptions) }
            .store(in: &cancellables)
        // @Published emits in willSet: use the emitted values, never the
        // service's property (it still holds the old value here).
        service.$isRestoringSubscriptions
            .removeDuplicates()
            .sink { [weak self] restoring in self?.restoringChanged(restoring) }
            .store(in: &cancellables)
        service.$pendingRestore
            .sink { [weak self] pending in self?.pendingRestoreChanged(pending) }
            .store(in: &cancellables)
        // A structural change that keeps the item count (an item replaced):
        // rebuilt after the publishing call finished updating `subscriptions`.
        service.$planRevision
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                self.structureDirty = true
                Task { @MainActor [weak self] in self?.flushStructureIfNeeded() }
            }
            .store(in: &cancellables)
    }

    // Pause

    func togglePause(currentItems: [OPCUAMonitoredItem]) {
        if pausedSnapshot == nil {
            pausedSnapshot = currentItems
            pausedIndex = Self.index(of: currentItems)
            pausedAt = .now
            pausedTrends = trends
        } else {
            pausedSnapshot = nil
            pausedIndex = [:]
            pausedAt = nil
            pausedTrends = nil
            // Samples collected during the pause appear at once.
            flushPending()
            trendRevision += 1
        }
        orderCache = nil
    }

    func togglePause() {
        togglePause(currentItems: items)
    }

    /// Clears all trends and their statistics.
    func clearHistories() {
        trends.removeAll()
        if pausedTrends != nil { pausedTrends = [:] }
        trendRevision += 1
    }

    // Reading

    /// Trend of a node id as the views should show it (frozen while paused):
    /// a parked node trend, else the trend of the first live item of that node.
    func trend(forKey key: String) -> MonitorTrendBuffer? {
        _ = trendRevision
        let source = pausedTrends ?? trends
        if let parked = source[.node(key)] { return parked }
        guard let item = currentItems.first(where: { $0.monitorNodeIdKey == key }) else { return nil }
        return source[.item(item.id)]
    }

    /// Trend of one monitored item (frozen while paused).
    func trend(for item: OPCUAMonitoredItem) -> MonitorTrendBuffer? {
        _ = trendRevision
        let source = pausedTrends ?? trends
        return source[.item(item.id)] ?? source[.node(item.monitorNodeIdKey)]
    }

    /// Trend of an item key (tests, exports).
    func trend(forItem key: OPCUAMonitoredItem.Key) -> MonitorTrendBuffer? {
        _ = trendRevision
        return (pausedTrends ?? trends)[.item(key)]
    }

    /// Server clock offset for a trend of `items`: taken from the trend that
    /// received a sample most recently, so one item with a stale clock
    /// reading doesn't move every curve's window into the past.
    func clockOffset(for items: [OPCUAMonitoredItem]) -> TimeInterval {
        var best: (received: Date, offset: TimeInterval)?
        for item in items {
            guard let trend = trend(for: item), let received = trend.lastReceivedAt else { continue }
            if let current = best, (current.received, current.offset) >= (received, trend.clockOffset) { continue }
            best = (received, trend.clockOffset)
        }
        return best?.offset ?? 0
    }

    /// Items to show (frozen while paused).
    var currentItems: [OPCUAMonitoredItem] {
        pausedSnapshot ?? items
    }

    func item(for key: OPCUAMonitoredItem.Key) -> OPCUAMonitoredItem? {
        if let snapshot = pausedSnapshot {
            return pausedIndex[key].flatMap { $0 < snapshot.count ? snapshot[$0] : nil }
        }
        return liveItem(for: key)
    }

    /// The live item, also while the Data Monitor is paused (Subscriptions
    /// view, item settings).
    func liveItem(for key: OPCUAMonitoredItem.Key) -> OPCUAMonitoredItem? {
        itemIndex[key].flatMap { $0 < items.count ? items[$0] : nil }
    }

    /// Filtered and sorted items. The order is computed once per change of
    /// structure, search or sort, not on every value update.
    func displayItems(search: String, sortKey: MonitorSortKey, ascending: Bool) -> [OPCUAMonitoredItem] {
        let source = currentItems
        let needle = search.trimmingCharacters(in: .whitespaces)
        if sortKey == .updated {
            let filtered = needle.isEmpty ? source : source.filter { Self.matches($0, needle) }
            return orderedByUpdate(filtered, ascending: ascending)
        }
        let index = isPaused ? pausedIndex : itemIndex
        if let cache = orderCache, cache.search == needle, cache.sortKey == sortKey,
           cache.ascending == ascending, cache.structureRevision == structureRevision, cache.paused == isPaused {
            return cache.keys.compactMap { index[$0].flatMap { $0 < source.count ? source[$0] : nil } }
        }
        let filtered = needle.isEmpty ? source : source.filter { Self.matches($0, needle) }
        let sorted = sortKey.sorted(filtered, ascending: ascending)
        orderCache = OrderCache(search: needle, sortKey: sortKey, ascending: ascending,
                                structureRevision: structureRevision, paused: isPaused, keys: sorted.map(\.id))
        return sorted
    }

    private static func matches(_ item: OPCUAMonitoredItem, _ needle: String) -> Bool {
        item.displayName.localizedCaseInsensitiveContains(needle)
            || item.monitorNodeIdKey.localizedCaseInsensitiveContains(needle)
    }

    /// Items sorted by last update, re-sorted at most every few seconds so rows
    /// don't jump under the pointer with every data batch.
    func orderedByUpdate(_ items: [OPCUAMonitoredItem], ascending: Bool, now: Date = Date()) -> [OPCUAMonitoredItem] {
        let sameItems = items.count == updateOrder.count && items.allSatisfy { updateOrder[$0.id] != nil }
        if !sameItems || ascending != updateOrderAscending || now.timeIntervalSince(updateOrderDate) > 3 {
            let sorted = MonitorSortKey.updated.sorted(items, ascending: ascending)
            updateOrder = Dictionary(sorted.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
            updateOrderDate = now
            updateOrderAscending = ascending
            return sorted
        }
        return items.sorted { updateOrder[$0.id, default: .max] < updateOrder[$1.id, default: .max] }
    }

    // Collection

    func ingest(_ changes: [OPCUADataChange], receivedAt: Date = .now) {
        guard !changes.isEmpty else { return }
        var didChange = false
        for change in changes {
            guard let number = Self.chartValue(of: change.value.value) else { continue }
            let key: TrendKey = change.itemKey.map { .item($0) } ?? .node(change.nodeId.toString())
            trends[key, default: MonitorTrendBuffer(capacity: capacityPerItem)]
                .append(number, at: change.timestamp, receivedAt: receivedAt,
                        serverTime: change.value.serverTimestamp)
            didChange = true
        }
        guard didChange else { return }
        if receivedAt.timeIntervalSince(lastRetentionSweep) > 30 {
            lastRetentionSweep = receivedAt
            sweepRetention(now: receivedAt)
        }
        // While paused nothing on screen changes; the resume shows it all.
        guard !isPaused else { return }
        trendsDirty = true
        scheduleFlush()
    }

    /// Drops samples older than the widest trend window.
    private func sweepRetention(now: Date) {
        for key in Array(trends.keys) {
            guard let offset = trends[key]?.clockOffset else { continue }
            trends[key]?.removeSamples(before: now.addingTimeInterval(offset - MonitorTrendWindow.retention))
        }
    }

    func subscriptionsChanged(_ subscriptions: [OPCUASubscription]) {
        latestSubscriptions = subscriptions
        let signature = Self.signature(of: subscriptions)
        if structureDirty || signature != structureSignature {
            flushStructure()
        } else {
            valuesDirty = true
            scheduleFlush()
        }
    }

    /// Old -> new server ids after a restore: the pause snapshot and the
    /// update order follow their items.
    func apply(_ remap: MonitoredItemRemap) {
        // Each key is mapped exactly once: old and new ids may overlap.
        if let snapshot = pausedSnapshot {
            pausedSnapshot = snapshot.compactMap { item in remap.map(item.id).map { item.rekeyed($0) } }
            pausedIndex = Self.index(of: pausedSnapshot ?? [])
        }
        var order: [OPCUAMonitoredItem.Key: Int] = [:]
        for (key, position) in updateOrder {
            if let mapped = remap.map(key), order[mapped] == nil { order[mapped] = position }
        }
        updateOrder = order
        trends = Self.rekeyed(trends, by: remap, nodes: trendNodes)
        if let paused = pausedTrends { pausedTrends = Self.rekeyed(paused, by: remap, nodes: trendNodes) }
        orderCache = nil
        structureDirty = true
    }

    /// Trends under the new item keys. A removed item (waiting to be
    /// re-created) parks its trend under its node. On a clash (a moved item
    /// merged into one the target already had, or values of the new item
    /// that arrived before the remap) both trends are merged: same node.
    private static func rekeyed(_ trends: [TrendKey: MonitorTrendBuffer], by remap: MonitoredItemRemap,
                                nodes: [OPCUAMonitoredItem.Key: String]) -> [TrendKey: MonitorTrendBuffer] {
        var result: [TrendKey: MonitorTrendBuffer] = [:]
        result.reserveCapacity(trends.count)
        var moved: [(TrendKey, MonitorTrendBuffer)] = []
        for (key, buffer) in trends {
            guard case .item(let item) = key else {
                result[key] = buffer
                continue
            }
            if let mapped = remap.map(item) {
                if mapped == item { result[key] = buffer } else { moved.append((.item(mapped), buffer)) }
            } else if let node = nodes[item] {
                moved.append((.node(node), buffer))
            }
        }
        for (key, buffer) in moved {
            if result[key] == nil { result[key] = buffer } else { result[key]?.merge(buffer) }
        }
        return result
    }

    func restoringChanged(_ restoring: Bool) {
        guard restoring != isRestoring else { return }
        isRestoring = restoring
        if !restoring {
            // Prune and re-snapshot with the restored list.
            structureDirty = true
            flushStructure()
        }
    }

    func pendingRestoreChanged(_ pending: [PendingRestoreItem]) {
        pendingNodeKeys = Set(pending.compactMap { $0.kind == .monitoredItem ? $0.nodeId?.toString() : nil })
        let count = pending.lazy.filter { $0.kind == .monitoredItem }.count
        if count != pendingItemCount { pendingItemCount = count }
    }

    // Publishing to the views

    private func scheduleFlush() {
        guard refreshInterval > .zero else {
            flushPending()
            return
        }
        guard flushTask == nil else { return }
        let interval = refreshInterval
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: interval)
            guard let self else { return }
            self.flushTask = nil
            self.flushPending()
        }
    }

    private func flushPending() {
        if structureDirty {
            flushStructure()
            return
        }
        if valuesDirty {
            valuesDirty = false
            items = latestSubscriptions.flatMap(\.monitoredItems)
        }
        if trendsDirty {
            trendsDirty = false
            if !isPaused { trendRevision += 1 }
        }
    }

    private func flushStructureIfNeeded() {
        if structureDirty { flushStructure() }
    }

    /// Items added, removed or re-created: new list, index and capacity;
    /// trends of items no longer monitored are dropped (all of them on
    /// disconnect), and a paused view keeps its frozen values.
    private func flushStructure() {
        structureDirty = false
        valuesDirty = false
        structureSignature = Self.signature(of: latestSubscriptions)
        let live = latestSubscriptions.flatMap(\.monitoredItems)
        items = live
        itemIndex = Self.index(of: live)
        structureRevision += 1
        for item in live { trendNodes[item.id] = item.monitorNodeIdKey }

        capacityPerItem = min(MonitorTrendBuffer.defaultCapacity,
                              max(600, Self.sampleBudget / max(live.count, 1)))
        // While restoring the list is in flux; pruning waits for the result.
        if !isRestoring {
            adoptParkedTrends(for: live)
            let liveKeys = Set(live.map(\.id))
            let keep: (TrendKey) -> Bool = { key in
                switch key {
                case .item(let item): return liveKeys.contains(item)
                case .node(let node): return self.pendingNodeKeys.contains(node)
                }
            }
            if trends.keys.contains(where: { !keep($0) }) {
                trends = trends.filter { keep($0.key) }
            }
            trendNodes = trendNodes.filter { liveKeys.contains($0.key) }
            for key in Array(trends.keys) where trends[key]?.capacity != capacityPerItem {
                trends[key]?.setCapacity(capacityPerItem)
            }
        }

        if let snapshot = pausedSnapshot {
            // Structure from the live list (new ids, added items), values
            // from the frozen one.
            let frozen = Dictionary(snapshot.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var merged = live.map { item in frozen[item.id].map { item.withValues(of: $0) } ?? item }
            if isRestoring {
                // A manual reconnect empties the live list until the restore
                // commits: frozen items wait for the remap instead of vanishing.
                let liveIds = Set(live.map(\.id))
                merged += snapshot.filter { !liveIds.contains($0.id) }
            }
            pausedSnapshot = merged
            pausedIndex = Self.index(of: merged)
        }
        if trendsDirty {
            trendsDirty = false
            if !isPaused { trendRevision += 1 }
        }
    }

    /// A live item without a trend takes over the parked trend of its node
    /// (an item re-created after it waited, changes that came without a key).
    private func adoptParkedTrends(for live: [OPCUAMonitoredItem]) {
        guard trends.keys.contains(where: { if case .node = $0 { true } else { false } }) else { return }
        for item in live {
            guard let parked = trends.removeValue(forKey: .node(item.monitorNodeIdKey)) else { continue }
            // The item may already have a short trend of its own (re-created
            // or first value ingested while restoring): merge, so the history
            // from before the outage is kept.
            if let own = trends[.item(item.id)] {
                var merged = parked
                merged.merge(own)
                trends[.item(item.id)] = merged
            } else {
                trends[.item(item.id)] = parked
            }
        }
    }

    private static func index(of items: [OPCUAMonitoredItem]) -> [OPCUAMonitoredItem.Key: Int] {
        var index: [OPCUAMonitoredItem.Key: Int] = [:]
        index.reserveCapacity(items.count)
        for (position, item) in items.enumerated() where index[item.id] == nil {
            index[item.id] = position
        }
        return index
    }

    /// Subscription ids and item counts: O(subscriptions), changes with
    /// nearly every structural change (`planRevision` catches the rest).
    private static func signature(of subscriptions: [OPCUASubscription]) -> [UInt64] {
        subscriptions.map { UInt64($0.id) << 32 | UInt64(UInt32(clamping: $0.monitoredItems.count)) }
    }

    /// Chartable number of a value; structures, strings and arrays yield nil.
    static func chartValue(of variant: OPCUAVariant) -> Double? {
        if let number = variant.typedValue.numericValue { return number }
        if case .statusCode(let code) = variant.typedValue { return Double(code) }
        return nil
    }
}

extension OPCUAMonitoredItem {
    /// The same item under new server ids (after a restore).
    func rekeyed(_ key: OPCUAMonitoredItem.Key) -> OPCUAMonitoredItem {
        guard key != id else { return self }
        var copy = OPCUAMonitoredItem(id: key.monitoredItemId, subscriptionId: key.subscriptionId,
                                      nodeId: nodeId, displayName: displayName,
                                      samplingInterval: samplingInterval, queueSize: queueSize,
                                      discardOldest: discardOldest, monitoringMode: monitoringMode,
                                      dataChangeFilter: dataChangeFilter)
        copy.lastValue = lastValue
        copy.lastUpdateTime = lastUpdateTime
        return copy
    }

    /// This item with the value of `frozen`.
    func withValues(of frozen: OPCUAMonitoredItem) -> OPCUAMonitoredItem {
        var copy = self
        copy.lastValue = frozen.lastValue
        copy.lastUpdateTime = frozen.lastUpdateTime
        return copy
    }
}
