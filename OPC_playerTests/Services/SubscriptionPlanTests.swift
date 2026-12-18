//
//  SubscriptionPlanTests.swift
//  OPC_playerTests
//
//  Pure parts of the reconnect restore: namespace remapping by URI, the
//  published item-id remap, the power activity options and the folding of
//  alarm condition events (refresh, overflow, Retain=false).
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class SubscriptionPlanTests: XCTestCase {

    // Namespace remap

    func test_namespaceTable_unchangedOrUnknown_isNil() {
        let table = ["http://opcfoundation.org/UA/", "urn:server", "urn:a", "urn:b"]
        XCTAssertNil(NamespaceRemap.table(old: table, new: table))
        XCTAssertNil(NamespaceRemap.table(old: [], new: table), "No old table: nothing to compare")
        XCTAssertNil(NamespaceRemap.table(old: table, new: []), "Unreadable new table: keep the ids")
        // Appended namespaces do not move existing ones.
        XCTAssertNil(NamespaceRemap.table(old: table, new: table + ["urn:c"]))
    }

    func test_namespaceTable_swappedAndMissing() throws {
        let old = ["http://opcfoundation.org/UA/", "urn:server", "urn:a", "urn:b", "urn:gone"]
        let new = ["http://opcfoundation.org/UA/", "urn:server", "urn:b", "urn:a"]
        let table = try XCTUnwrap(NamespaceRemap.table(old: old, new: new))
        XCTAssertEqual(table[2], .some(3))
        XCTAssertEqual(table[3], .some(2))
        XCTAssertEqual(table[4], .some(nil), "A vanished URI maps to nil")
        XCTAssertFalse(table.keys.contains(1), "Unchanged indices are not in the table")

        XCTAssertEqual(NamespaceRemap.remap(OPCUANodeId(namespaceIndex: 2, stringId: "Temp"), with: table),
                       OPCUANodeId(namespaceIndex: 3, stringId: "Temp"))
        XCTAssertNil(NamespaceRemap.remap(OPCUANodeId(namespaceIndex: 4, numericId: 7), with: table))
        XCTAssertEqual(NamespaceRemap.remap(OPCUANodeId(numericId: 2258), with: table), OPCUANodeId(numericId: 2258),
                       "ns=0 never moves")
        XCTAssertEqual(NamespaceRemap.remap(OPCUANodeId(namespaceIndex: 9, numericId: 1), with: table),
                       OPCUANodeId(namespaceIndex: 9, numericId: 1), "Unknown indices stay")
    }

    func test_namespaceRemap_eventFieldKeys() throws {
        let table: [UInt16: UInt16?] = [2: UInt16?.some(3), 4: UInt16?.none]
        XCTAssertEqual(NamespaceRemap.remapFieldKey("2:Speed", with: table), "3:Speed")
        XCTAssertEqual(NamespaceRemap.remapFieldKey("2:State/2:Id", with: table), "3:State/3:Id")
        XCTAssertEqual(NamespaceRemap.remapFieldKey("ActiveState/Id", with: table), "ActiveState/Id")
        XCTAssertEqual(NamespaceRemap.remapFieldKey("1:Other", with: table), "1:Other")
        XCTAssertNil(NamespaceRemap.remapFieldKey("4:Lost", with: table))
    }

    // Item id remap

    func test_itemRemap_mapsMovedDropsRemovedKeepsOthers() {
        let a = OPCUAMonitoredItem.Key(subscriptionId: 1, monitoredItemId: 1)
        let b = OPCUAMonitoredItem.Key(subscriptionId: 1, monitoredItemId: 2)
        let c = OPCUAMonitoredItem.Key(subscriptionId: 1, monitoredItemId: 3)
        let other = OPCUAMonitoredItem.Key(subscriptionId: 9, monitoredItemId: 9)
        var remap = MonitoredItemRemap(sequence: 1)
        // Recycled ids: B gets A's old id, A is waiting (removed).
        remap.items[b] = a
        remap.removed = [a]
        remap.items[c] = OPCUAMonitoredItem.Key(subscriptionId: 5, monitoredItemId: 3)
        remap.subscriptions[1] = 5

        XCTAssertNil(remap.map(a), "The waiting item's selection is dropped, not moved onto B")
        XCTAssertEqual(remap.map(b), a)
        XCTAssertEqual(remap.map(other), other)
        XCTAssertEqual(remap.map([a, b, c, other]), [a, OPCUAMonitoredItem.Key(subscriptionId: 5, monitoredItemId: 3), other])
        XCTAssertEqual(remap.mapSubscription(1), 5)
        XCTAssertEqual(remap.mapSubscription(7), 7)
    }

    func test_navigationState_followsRemap() {
        let old = OPCUAMonitoredItem.Key(subscriptionId: 1, monitoredItemId: 4)
        let new = OPCUAMonitoredItem.Key(subscriptionId: 2, monitoredItemId: 8)
        let gone = OPCUAMonitoredItem.Key(subscriptionId: 1, monitoredItemId: 5)
        var remap = MonitoredItemRemap(sequence: 1)
        remap.items[old] = new
        remap.removed = [gone]

        let state = TestEnvironment.navigationState()
        state.monitorSelection = [old, gone]
        state.monitorSelectedItemID = old
        state.apply(remap)
        XCTAssertEqual(state.monitorSelection, [new])
        XCTAssertEqual(state.monitorSelectedItemID, new)

        var snapshot = NavigationState.ConnectionSnapshot()
        snapshot.monitorSelection = [gone]
        snapshot.monitorSelectedItemID = gone
        snapshot.apply(remap)
        XCTAssertTrue(snapshot.monitorSelection.isEmpty)
        XCTAssertNil(snapshot.monitorSelectedItemID)
    }

    func test_connectionLossStatuses() {
        XCTAssertTrue(OPCUAStatusCode(code: 0x800D0000).isConnectionLoss)
        XCTAssertTrue(OPCUAStatusCode(code: 0x80860000).isConnectionLoss)
        XCTAssertFalse(OPCUAStatusCode(code: 0x80340000).isConnectionLoss, "BadNodeIdUnknown is retried, not a loss")
        XCTAssertFalse(OPCUAStatusCode(code: 0x808A0000).isConnectionLoss, "BadNotConnected is about a variable")
    }

    // Power activity

    func test_powerActivityOptions() {
        XCTAssertEqual(PowerActivityController.options(clientAlive: false, recording: true, preventSleep: true), [])
        let connected = PowerActivityController.options(clientAlive: true, recording: false, preventSleep: true)
        XCTAssertEqual(connected, .userInitiatedAllowingIdleSystemSleep)
        XCTAssertFalse(connected.contains(.idleSystemSleepDisabled), "A plain connection lets the Mac sleep")
        XCTAssertTrue(PowerActivityController.options(clientAlive: true, recording: true, preventSleep: true)
            .contains(.idleSystemSleepDisabled))
        XCTAssertFalse(PowerActivityController.options(clientAlive: true, recording: true, preventSleep: false)
            .contains(.idleSystemSleepDisabled))
    }

    // Condition events

    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func condition(_ id: UInt32, branch: String? = nil, retain: Bool = true) -> OPCUAEvent {
        var fields: [String: OPCUAVariant] = ["Retain": OPCUAVariant(typedValue: .boolean(retain), type: .boolean)]
        if let branch { fields["BranchId"] = OPCUAVariant(typedValue: .nodeId(branch), type: .nodeId) }
        return OPCUAEvent(sourceNode: OPCUANodeId(numericId: 2253), eventType: "i=2915", fields: fields,
                          conditionId: OPCUANodeId(namespaceIndex: 1, numericId: id))
    }

    private func event(_ type: String) -> OPCUAEvent {
        OPCUAEvent(sourceNode: OPCUANodeId(numericId: 2253), eventType: type)
    }

    func test_refreshEnd_dropsConditionsNotResent() {
        var tracker = SubscriptionViewModel.ConditionTracker()
        var states = SubscriptionViewModel.foldConditionEvents([condition(1), condition(2)], into: [:],
                                                               now: start, tracker: &tracker)
        XCTAssertEqual(states.count, 2)
        states = SubscriptionViewModel.foldConditionEvents([event("i=2787"), condition(1), event("i=2788")],
                                                           into: states, now: start, tracker: &tracker)
        XCTAssertEqual(Set(states.keys), ["ns=1;i=1"])
    }

    func test_overflowDuringRefresh_keepsConditions() {
        var tracker = SubscriptionViewModel.ConditionTracker()
        var states = SubscriptionViewModel.foldConditionEvents([condition(1), condition(2)], into: [:],
                                                               now: start, tracker: &tracker)
        states = SubscriptionViewModel.foldConditionEvents([event("i=2787"), event("i=3035"), condition(1), event("i=2788")],
                                                           into: states, now: start, tracker: &tracker)
        XCTAssertEqual(states.count, 2, "Events were lost: nothing may be removed")
        XCTAssertEqual(tracker.overflowEvents, 1)
    }

    func test_overflowEvent_detectedByTypeField() {
        let compact = OPCUAEvent(sourceNode: OPCUANodeId(numericId: 2253), eventType: "",
                                 fields: ["EventId": OPCUAVariant(typedValue: .nodeId("i=3035"), type: .nodeId)])
        XCTAssertTrue(SubscriptionViewModel.isOverflowEvent(compact))
        XCTAssertFalse(SubscriptionViewModel.isOverflowEvent(condition(1)))
    }

    func test_refreshRequired_isReported() {
        var tracker = SubscriptionViewModel.ConditionTracker()
        _ = SubscriptionViewModel.foldConditionEvents([event("i=2789")], into: [:], now: start, tracker: &tracker)
        XCTAssertTrue(tracker.refreshRequired)
    }

    func test_retainFalse_branchGoesAtOnce_conditionAfterGrace() {
        var tracker = SubscriptionViewModel.ConditionTracker()
        var states = SubscriptionViewModel.foldConditionEvents(
            [condition(1), condition(1, branch: "i=77")], into: [:], now: start, tracker: &tracker)
        XCTAssertEqual(states.count, 2)

        states = SubscriptionViewModel.foldConditionEvents(
            [condition(1, retain: false), condition(1, branch: "i=77", retain: false)],
            into: states, now: start, tracker: &tracker)
        XCTAssertEqual(Set(states.keys), ["ns=1;i=1"], "The branch is gone, the condition stays a while")

        let later = start.addingTimeInterval(SubscriptionViewModel.clearedConditionGrace + 1)
        states = SubscriptionViewModel.foldConditionEvents([OPCUAEvent](), into: states, now: later, tracker: &tracker)
        XCTAssertTrue(states.isEmpty)
    }

    func test_retainedAgain_cancelsRemoval() {
        var tracker = SubscriptionViewModel.ConditionTracker()
        var states = SubscriptionViewModel.foldConditionEvents([condition(1, retain: false)], into: [:],
                                                               now: start, tracker: &tracker)
        states = SubscriptionViewModel.foldConditionEvents([condition(1, retain: true)], into: states,
                                                           now: start.addingTimeInterval(10), tracker: &tracker)
        let later = start.addingTimeInterval(SubscriptionViewModel.clearedConditionGrace + 60)
        states = SubscriptionViewModel.foldConditionEvents([OPCUAEvent](), into: states, now: later, tracker: &tracker)
        XCTAssertEqual(states.count, 1)
    }
}
