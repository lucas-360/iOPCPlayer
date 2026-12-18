//
//  MonitorSessionStoreTests.swift
//  OPC_playerTests
//
//  Data Monitor store: trends, pause, pruning, restore remap and display order
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class MonitorSessionStoreTests: XCTestCase {
    private let nodeA = OPCUANodeId(namespaceIndex: 2, numericId: 1)
    private let nodeB = OPCUANodeId(namespaceIndex: 2, numericId: 2)
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// Synchronous publishing, so every call is visible at once.
    private func makeStore() -> MonitorSessionStore {
        MonitorSessionStore(refreshInterval: .zero)
    }

    private func item(_ node: OPCUANodeId, name: String, subscription: UInt32 = 1, id: UInt32,
                      value: Double? = nil, updated: Date? = nil) -> OPCUAMonitoredItem {
        var item = OPCUAMonitoredItem(id: id, subscriptionId: subscription, nodeId: node, displayName: name)
        if let value {
            item.lastValue = OPCUADataValue(value: OPCUAVariant(value: value, type: .double))
            item.lastUpdateTime = updated ?? t0
        }
        return item
    }

    private func subscription(_ id: UInt32, _ items: [OPCUAMonitoredItem]) -> OPCUASubscription {
        var subscription = OPCUASubscription(id: id)
        subscription.monitoredItems = items
        return subscription
    }

    private func change(_ node: OPCUANodeId, _ variant: OPCUAVariant, at seconds: Double) -> OPCUADataChange {
        OPCUADataChange(nodeId: node, displayName: "x", value: OPCUADataValue(value: variant),
                        timestamp: t0.addingTimeInterval(seconds))
    }

    private func number(_ node: OPCUANodeId, _ value: Double, at seconds: Double) -> OPCUADataChange {
        change(node, OPCUAVariant(value: value, type: .double), at: seconds)
    }

    /// A change of one monitored item (as the service sends them).
    private func number(_ node: OPCUANodeId, _ value: Double, at seconds: Double,
                        item key: OPCUAMonitoredItem.Key) -> OPCUADataChange {
        OPCUADataChange(nodeId: node, displayName: "x",
                        value: OPCUADataValue(value: OPCUAVariant(value: value, type: .double)),
                        timestamp: t0.addingTimeInterval(seconds), itemKey: key)
    }

    private func key(_ subscription: UInt32, _ item: UInt32) -> OPCUAMonitoredItem.Key {
        OPCUAMonitoredItem.Key(subscriptionId: subscription, monitoredItemId: item)
    }

    // Collection

    func test_onlyNumbersAndStatusCodes_areRecorded() {
        let store = makeStore()
        store.ingest([
            number(nodeA, 1.5, at: 0),
            change(nodeB, OPCUAVariant(value: "text", type: .string), at: 0),
        ])
        store.ingest([change(OPCUANodeId(numericId: 99), OPCUAVariant(value: UInt32(0x8000_0000), type: .statusCode), at: 1)])
        XCTAssertEqual(store.trend(forKey: nodeA.toString())?.count, 1)
        XCTAssertNil(store.trend(forKey: nodeB.toString()))
        XCTAssertEqual(store.trend(forKey: "i=99")?.last?.value, Double(0x8000_0000))
    }

    func test_pause_keepsSampling_butFreezesWhatIsShown() {
        let store = makeStore()
        let live = item(nodeA, name: "A", id: 1, value: 1)
        store.subscriptionsChanged([subscription(1, [live])])
        store.ingest([number(nodeA, 1, at: 0)])

        store.togglePause()
        XCTAssertTrue(store.isPaused)
        store.ingest([number(nodeA, 2, at: 1), number(nodeA, 3, at: 2)])
        store.subscriptionsChanged([subscription(1, [item(nodeA, name: "A", id: 1, value: 3)])])

        // Frozen: one sample and the old value.
        XCTAssertEqual(store.trend(forKey: nodeA.toString())?.count, 1)
        XCTAssertEqual(store.currentItems.first?.lastValue?.value.typedValue.numericValue, 1)

        store.togglePause()
        // Nothing was lost while paused.
        XCTAssertEqual(store.trend(forKey: nodeA.toString())?.samples.map(\.value), [1, 2, 3])
        XCTAssertEqual(store.currentItems.first?.lastValue?.value.typedValue.numericValue, 3)
    }

    func test_removedItems_arePruned() {
        let store = makeStore()
        store.subscriptionsChanged([subscription(1, [item(nodeA, name: "A", id: 1), item(nodeB, name: "B", id: 2)])])
        store.ingest([number(nodeA, 1, at: 0), number(nodeB, 2, at: 0)])
        store.subscriptionsChanged([subscription(1, [item(nodeA, name: "A", id: 1)])])
        XCTAssertNotNil(store.trend(forKey: nodeA.toString()))
        XCTAssertNil(store.trend(forKey: nodeB.toString()))
        // Disconnect: everything goes.
        store.subscriptionsChanged([])
        XCTAssertNil(store.trend(forKey: nodeA.toString()))
        XCTAssertTrue(store.items.isEmpty)
    }

    func test_trends_surviveRestore() {
        let store = makeStore()
        store.subscriptionsChanged([subscription(1, [item(nodeA, name: "A", id: 1), item(nodeB, name: "B", id: 2)])])
        store.ingest([number(nodeA, 1, at: 0), number(nodeB, 2, at: 0)])

        store.restoringChanged(true)
        XCTAssertTrue(store.isRestoring)
        // The list is in flux while restoring: nothing is pruned.
        store.subscriptionsChanged([])
        XCTAssertNotNil(store.trend(forKey: nodeA.toString()))

        // B waits to be re-created: its trend is kept for when it is back.
        store.pendingRestoreChanged([PendingRestoreItem(id: UUID(), kind: .monitoredItem, displayName: "B",
                                                        nodeId: nodeB, lastError: nil, attempts: 1, isGivenUp: false)])
        store.subscriptionsChanged([subscription(7, [item(nodeA, name: "A", subscription: 7, id: 3)])])
        store.restoringChanged(false)
        XCTAssertEqual(store.pendingItemCount, 1)
        XCTAssertEqual(store.trend(forKey: nodeA.toString())?.count, 1)
        XCTAssertEqual(store.trend(forKey: nodeB.toString())?.count, 1)
    }

    func test_pauseSnapshot_followsRemap_andKeepsFrozenValues() {
        let store = makeStore()
        store.subscriptionsChanged([subscription(1, [item(nodeA, name: "A", id: 1, value: 10),
                                                     item(nodeB, name: "B", id: 2, value: 20)])])
        store.togglePause()

        // Restore: A gets new ids, B is gone (pending).
        let oldA = OPCUAMonitoredItem.Key(subscriptionId: 1, monitoredItemId: 1)
        let oldB = OPCUAMonitoredItem.Key(subscriptionId: 1, monitoredItemId: 2)
        let newA = OPCUAMonitoredItem.Key(subscriptionId: 5, monitoredItemId: 1)
        var remap = MonitoredItemRemap(sequence: 1)
        remap.items[oldA] = newA
        remap.removed.insert(oldB)
        store.apply(remap)
        store.subscriptionsChanged([subscription(5, [item(nodeA, name: "A", subscription: 5, id: 1, value: 99)])])

        let snapshot = try? XCTUnwrap(store.pausedSnapshot)
        XCTAssertEqual(snapshot?.map(\.id), [newA])
        XCTAssertEqual(snapshot?.first?.lastValue?.value.typedValue.numericValue, 10)
        XCTAssertEqual(store.item(for: newA)?.lastValue?.value.typedValue.numericValue, 10)
    }

    /// Manual reconnect: the service empties `subscriptions` while restoring,
    /// then publishes the remap and the re-created list.
    func test_pauseSnapshot_survivesEmptyListDuringManualReconnect() {
        let store = makeStore()
        store.subscriptionsChanged([subscription(1, [item(nodeA, name: "A", id: 1, value: 10)])])
        store.ingest([number(nodeA, 10, at: 0)])
        store.togglePause()

        store.restoringChanged(true)
        store.subscriptionsChanged([])
        XCTAssertEqual(store.currentItems.map(\.displayName), ["A"], "Frozen rows stay during the gap")

        let oldA = OPCUAMonitoredItem.Key(subscriptionId: 1, monitoredItemId: 1)
        let newA = OPCUAMonitoredItem.Key(subscriptionId: 3, monitoredItemId: 7)
        var remap = MonitoredItemRemap(sequence: 1)
        remap.items[oldA] = newA
        store.apply(remap)
        store.subscriptionsChanged([subscription(3, [item(nodeA, name: "A", subscription: 3, id: 7, value: 99)])])
        store.restoringChanged(false)

        XCTAssertTrue(store.isPaused)
        XCTAssertEqual(store.pausedSnapshot?.map(\.id), [newA])
        XCTAssertEqual(store.item(for: newA)?.lastValue?.value.typedValue.numericValue, 10)
        // The live value is there for views that ignore the pause.
        XCTAssertEqual(store.liveItem(for: newA)?.lastValue?.value.typedValue.numericValue, 99)
    }

    func test_frozenLeftovers_areDroppedOnceRestoreEnds() {
        let store = makeStore()
        store.subscriptionsChanged([subscription(1, [item(nodeA, name: "A", id: 1, value: 1),
                                                     item(nodeB, name: "B", id: 2, value: 2)])])
        store.togglePause()
        store.restoringChanged(true)
        store.subscriptionsChanged([])
        // B could not be re-created: no remap entry, not in the restored list.
        store.subscriptionsChanged([subscription(1, [item(nodeA, name: "A", id: 1, value: 5)])])
        store.restoringChanged(false)
        XCTAssertEqual(store.pausedSnapshot?.map(\.displayName), ["A"])
    }

    func test_liveItem_ignoresPause() {
        let store = makeStore()
        let key = OPCUAMonitoredItem.Key(subscriptionId: 1, monitoredItemId: 1)
        store.subscriptionsChanged([subscription(1, [item(nodeA, name: "A", id: 1, value: 1)])])
        store.togglePause()
        store.subscriptionsChanged([subscription(1, [item(nodeA, name: "A", id: 1, value: 2)])])
        XCTAssertEqual(store.item(for: key)?.lastValue?.value.typedValue.numericValue, 1)
        XCTAssertEqual(store.liveItem(for: key)?.lastValue?.value.typedValue.numericValue, 2)
    }

    func test_sameNodeInTwoSubscriptions_hasOneTrendPerItem() {
        let store = makeStore()
        let fast = item(nodeA, name: "A", id: 1)
        let slow = item(nodeA, name: "A", subscription: 2, id: 1)
        store.subscriptionsChanged([subscription(1, [fast]), subscription(2, [slow])])
        store.ingest([number(nodeA, 1, at: 0, item: fast.id), number(nodeA, 1, at: 0, item: slow.id)])
        store.ingest([number(nodeA, 2, at: 0.1, item: fast.id), number(nodeA, 3, at: 0.2, item: fast.id)])
        store.ingest([number(nodeA, 3, at: 0.2, item: slow.id)])
        XCTAssertEqual(store.trend(for: fast)?.samples.map(\.value), [1, 2, 3])
        XCTAssertEqual(store.trend(for: slow)?.samples.map(\.value), [1, 3])
        XCTAssertEqual(store.trend(forItem: slow.id)?.count, 2)
    }

    func test_itemTrends_followRemap_andRemovedItemsPark() {
        let store = makeStore()
        let a = item(nodeA, name: "A", id: 1), b = item(nodeB, name: "B", id: 2)
        store.subscriptionsChanged([subscription(1, [a, b])])
        store.ingest([number(nodeA, 1, at: 0, item: a.id), number(nodeB, 2, at: 0, item: b.id)])

        // Reconnect: A gets new ids, B waits to be re-created.
        store.restoringChanged(true)
        var remap = MonitoredItemRemap(sequence: 1)
        remap.items[a.id] = key(4, 9)
        remap.removed.insert(b.id)
        store.apply(remap)
        store.pendingRestoreChanged([PendingRestoreItem(id: UUID(), kind: .monitoredItem, displayName: "B",
                                                        nodeId: nodeB, lastError: nil, attempts: 1, isGivenUp: false)])
        store.subscriptionsChanged([subscription(4, [item(nodeA, name: "A", subscription: 4, id: 9)])])
        store.restoringChanged(false)
        XCTAssertEqual(store.trend(forItem: key(4, 9))?.samples.map(\.value), [1])
        XCTAssertNil(store.trend(forItem: a.id))
        // B's samples are kept under its node until B is back.
        XCTAssertEqual(store.trend(forKey: nodeB.toString())?.count, 1)

        // B is re-created later (no remap entry): it takes its old trend over.
        store.pendingRestoreChanged([])
        let newB = item(nodeB, name: "B", subscription: 4, id: 10)
        store.subscriptionsChanged([subscription(4, [item(nodeA, name: "A", subscription: 4, id: 9), newB])])
        store.ingest([number(nodeB, 5, at: 1, item: newB.id)])
        XCTAssertEqual(store.trend(for: newB)?.samples.map(\.value), [2, 5])
    }

    /// A waiting item re-created while the restore is still running gets a
    /// sample of its own first: the parked history is merged in, not dropped.
    func test_parkedTrend_mergesWithTheNewItemsOwnTrend() {
        let store = makeStore()
        let b = item(nodeB, name: "B", id: 2)
        store.subscriptionsChanged([subscription(1, [b])])
        store.ingest([number(nodeB, 1, at: 0, item: b.id), number(nodeB, 2, at: 1, item: b.id)])

        store.restoringChanged(true)
        var remap = MonitoredItemRemap(sequence: 1)
        remap.removed.insert(b.id)
        store.apply(remap)
        let newB = item(nodeB, name: "B", subscription: 4, id: 10)
        store.subscriptionsChanged([subscription(4, [newB])])
        store.ingest([number(nodeB, 5, at: 3, item: newB.id)])
        store.restoringChanged(false)

        XCTAssertEqual(store.trend(for: newB)?.samples.map(\.value), [1, 2, 5])
        XCTAssertEqual(store.trend(for: newB)?.receivedCount, 3)
    }

    /// Move into a subscription that monitors the node already: both trends
    /// are samples of one node and end up in the target item's trend.
    func test_mergedMove_combinesTheTrends() {
        let store = makeStore()
        let source = item(nodeA, name: "A", id: 1)
        let target = item(nodeA, name: "A", subscription: 2, id: 5)
        store.subscriptionsChanged([subscription(1, [source]), subscription(2, [target])])
        store.ingest([number(nodeA, 1, at: 0, item: source.id), number(nodeA, 9, at: 2, item: source.id),
                      number(nodeA, 7, at: 1, item: target.id)])
        var remap = MonitoredItemRemap(sequence: 1)
        remap.items[source.id] = target.id
        store.apply(remap)
        store.subscriptionsChanged([subscription(1, []), subscription(2, [target])])
        XCTAssertEqual(store.trend(for: target)?.samples.map(\.value), [1, 7, 9])
        XCTAssertEqual(store.trend(for: target)?.sessionMax?.value, 9)
        XCTAssertNil(store.trend(forItem: source.id))
    }

    func test_pausedTrends_followRemap() {
        let store = makeStore()
        let a = item(nodeA, name: "A", id: 1)
        store.subscriptionsChanged([subscription(1, [a])])
        store.ingest([number(nodeA, 1, at: 0, item: a.id)])
        store.togglePause()
        var remap = MonitoredItemRemap(sequence: 1)
        remap.items[a.id] = key(3, 3)
        store.apply(remap)
        store.subscriptionsChanged([subscription(3, [item(nodeA, name: "A", subscription: 3, id: 3)])])
        XCTAssertEqual(store.trend(forItem: key(3, 3))?.count, 1, "The frozen trend follows its item")
        store.togglePause()
        XCTAssertEqual(store.trend(forItem: key(3, 3))?.count, 1)
    }

    /// Changes without an item key (older paths) share a node trend.
    func test_changesWithoutItemKey_shareTheNodeTrend() {
        let store = makeStore()
        store.subscriptionsChanged([subscription(1, [item(nodeA, name: "A", id: 1)]),
                                    subscription(2, [item(nodeA, name: "A", subscription: 2, id: 1)])])
        // Both subscriptions report the same value changes (one misses one).
        store.ingest([number(nodeA, 1, at: 0), number(nodeA, 1, at: 0)])
        store.ingest([number(nodeA, 2, at: 1)])
        store.ingest([number(nodeA, 3, at: 2), number(nodeA, 3, at: 2)])
        XCTAssertEqual(store.trend(forKey: nodeA.toString())?.samples.map(\.value), [1, 2, 3])
        XCTAssertEqual(store.trend(forKey: nodeA.toString())?.receivedCount, 3)
    }

    /// A value unchanged for hours has an old source timestamp; the window
    /// must still end at the server's current time.
    func test_clockOffset_ignoresStaleSourceTimestamps() {
        let store = makeStore()
        let a = item(nodeA, name: "A", id: 1)
        let b = item(nodeB, name: "B", id: 2)
        store.subscriptionsChanged([subscription(1, [a, b])])
        let received = t0.addingTimeInterval(4 * 3600)
        // A: stale source time, no server timestamp; B: fresh, received later.
        store.ingest([number(nodeA, 1, at: 0)], receivedAt: received)
        store.ingest([number(nodeB, 2, at: 4 * 3600 + 1.5)], receivedAt: received.addingTimeInterval(1))
        XCTAssertEqual(store.clockOffset(for: [a, b]), 0.5, accuracy: 0.001)

        // With a server timestamp the stale source time doesn't matter at all.
        let stale = OPCUADataChange(nodeId: nodeA, displayName: "A",
                                    value: OPCUADataValue(value: OPCUAVariant(value: 5.0, type: .double),
                                                          sourceTimestamp: t0,
                                                          serverTimestamp: received.addingTimeInterval(2.25)),
                                    timestamp: t0)
        store.ingest([stale], receivedAt: received.addingTimeInterval(2))
        XCTAssertEqual(store.clockOffset(for: [a]), 0.25, accuracy: 0.001)
        XCTAssertEqual(store.clockOffset(for: [b, a]), 0.25, accuracy: 0.001, "Most recently received wins")
    }

    func test_remap_appliesOncePerKey_withRecycledIds() {
        let store = makeStore()
        // Ids swap: (1,1) -> (1,2) and (1,2) -> (1,1).
        store.subscriptionsChanged([subscription(1, [item(nodeA, name: "A", id: 1, value: 1),
                                                     item(nodeB, name: "B", id: 2, value: 2)])])
        store.togglePause()
        let k1 = OPCUAMonitoredItem.Key(subscriptionId: 1, monitoredItemId: 1)
        let k2 = OPCUAMonitoredItem.Key(subscriptionId: 1, monitoredItemId: 2)
        var remap = MonitoredItemRemap(sequence: 1)
        remap.items[k1] = k2
        remap.items[k2] = k1
        store.apply(remap)
        let snapshot = store.pausedSnapshot ?? []
        XCTAssertEqual(snapshot.first { $0.nodeId == nodeA }?.id, k2)
        XCTAssertEqual(snapshot.first { $0.nodeId == nodeB }?.id, k1)
    }

    func test_valueUpdates_reachDisplayItems_throughCachedOrder() {
        let store = makeStore()
        store.subscriptionsChanged([subscription(1, [item(nodeB, name: "Beta", id: 1, value: 1),
                                                     item(nodeA, name: "Alpha", id: 2, value: 1)])])
        let first = store.displayItems(search: "", sortKey: .name, ascending: true)
        XCTAssertEqual(first.map(\.displayName), ["Alpha", "Beta"])

        // Values only (same structure): order cached, values fresh.
        store.subscriptionsChanged([subscription(1, [item(nodeB, name: "Beta", id: 1, value: 5),
                                                     item(nodeA, name: "Alpha", id: 2, value: 6)])])
        let second = store.displayItems(search: "", sortKey: .name, ascending: true)
        XCTAssertEqual(second.map(\.displayName), ["Alpha", "Beta"])
        XCTAssertEqual(second.map { $0.lastValue?.value.typedValue.numericValue }, [6, 5])

        XCTAssertEqual(store.displayItems(search: "alp", sortKey: .name, ascending: true).map(\.displayName), ["Alpha"])
        XCTAssertEqual(store.displayItems(search: "", sortKey: .added, ascending: false).map(\.displayName), ["Alpha", "Beta"])
    }

    func test_orderedByUpdate_isStableForThreeSeconds() {
        let store = makeStore()
        let a = item(nodeA, name: "A", id: 1, value: 1, updated: t0)
        let b = item(nodeB, name: "B", id: 2, value: 1, updated: t0.addingTimeInterval(1))
        let now = Date()
        XCTAssertEqual(store.orderedByUpdate([a, b], ascending: true, now: now).map(\.displayName), ["A", "B"])

        // A updates; within 3 s the rows stay where they are.
        let newerA = item(nodeA, name: "A", id: 1, value: 2, updated: t0.addingTimeInterval(5))
        XCTAssertEqual(store.orderedByUpdate([newerA, b], ascending: true, now: now.addingTimeInterval(2)).map(\.displayName),
                       ["A", "B"])
        XCTAssertEqual(store.orderedByUpdate([newerA, b], ascending: true, now: now.addingTimeInterval(4)).map(\.displayName),
                       ["B", "A"])
    }

    func test_clearHistories_resetsTrends() {
        let store = makeStore()
        store.subscriptionsChanged([subscription(1, [item(nodeA, name: "A", id: 1)])])
        store.ingest([number(nodeA, 1, at: 0)])
        store.clearHistories()
        XCTAssertNil(store.trend(forKey: nodeA.toString()))
    }

    func test_perConnectionAddCoordinator_isIndependent() {
        let first = makeStore()
        let second = makeStore()
        XCTAssertFalse(first.addCoordinator === second.addCoordinator)
        XCTAssertFalse(first.addCoordinator === MonitorAddCoordinator.shared)
        XCTAssertEqual(first.addCoordinator.phase, .idle)
    }
}
