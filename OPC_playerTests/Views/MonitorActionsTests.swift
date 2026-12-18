//
//  MonitorActionsTests.swift
//  OPC_playerTests
//
//  Data Monitor actions: history hand-off, copied NodeIds, move menu titles, window lifecycle
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
import AppKit
@testable import OPC_player

@MainActor
final class MonitorActionsTests: XCTestCase {
    private let nodeA = OPCUANodeId(namespaceIndex: 2, numericId: 1)
    private let nodeB = OPCUANodeId(namespaceIndex: 2, stringId: "Line1.Speed")

    private func item(_ node: OPCUANodeId, name: String, subscription: UInt32 = 1, id: UInt32) -> OPCUAMonitoredItem {
        OPCUAMonitoredItem(id: id, subscriptionId: subscription, nodeId: node, displayName: name)
    }

    func test_historyRequest_hasEachNodeOnce() {
        // The same node in two subscriptions is one history series.
        let items = [item(nodeA, name: "A", id: 1), item(nodeB, name: "B", id: 2),
                     item(nodeA, name: "A", subscription: 2, id: 1)]
        let request = MonitorHistoryHandoff.request(for: items)
        XCTAssertEqual(request.nodeIds, [nodeA, nodeB])
        XCTAssertEqual(request.displayNames, ["A", "B"])
        XCTAssertEqual(request.source, .server)
        XCTAssertNil(request.range)
    }

    func test_openHistory_selectsTheHistoryTab() {
        let navigation = TestEnvironment.navigationState()
        navigation.openHistory(MonitorHistoryHandoff.request(for: [item(nodeA, name: "A", id: 1)]))
        XCTAssertEqual(navigation.selectedTab, .history)
        XCTAssertEqual(navigation.takeHistoryRequest()?.nodeIds, [nodeA])
        XCTAssertNil(navigation.historyRequest)
    }

    func test_nodeIdList_onePerLine() {
        let text = MonitorExport.nodeIdList([item(nodeA, name: "A", id: 1), item(nodeB, name: "B", id: 2)])
        XCTAssertEqual(text, "ns=2;i=1\nns=2;s=Line1.Speed")
    }

    func test_copyProvider_offersNodeIdsAndRows() {
        let provider = MonitorExport.copyProvider([item(nodeA, name: "A", id: 1)], namespaces: [])
        XCTAssertTrue(provider.hasItemConformingToTypeIdentifier("public.utf8-plain-text")
                      || provider.canLoadObject(ofClass: NSString.self))
        XCTAssertTrue(provider.registeredTypeIdentifiers.contains("public.utf8-tab-separated-values-text"))
    }

    func test_subscriptionTitle_marksTheTarget() {
        var subscription = OPCUASubscription(id: 3)
        subscription.publishingInterval = 500
        let plain = MonitorSubscriptionText.title(subscription, isTarget: false)
        let target = MonitorSubscriptionText.title(subscription, isTarget: true)
        XCTAssertTrue(plain.contains("3"))
        XCTAssertNotEqual(plain, target)
        XCTAssertTrue(target.hasPrefix(plain))
    }

    func test_toggleRequest_titleNamesTheNewValue() {
        let on = MonitorToggleRequest(item: item(nodeA, name: "Pump", id: 1), newValue: true)
        let off = MonitorToggleRequest(item: item(nodeA, name: "Pump", id: 1), newValue: false)
        XCTAssertTrue(on.title.contains("Pump"))
        XCTAssertNotEqual(on.title, off.title)
    }

    /// A replaced root may appear before the old one disappears: the flag
    /// stays set while one is on screen.
    func test_windowLifecycle_survivesOverlappingAppear() {
        let navigation = TestEnvironment.navigationState()
        let base = MonitorWindowLifecycle.visibleRoots
        MonitorWindowLifecycle.appeared(navigation)
        MonitorWindowLifecycle.appeared(navigation)
        MonitorWindowLifecycle.disappeared(navigation)
        XCTAssertTrue(navigation.isMonitorPoppedOut)
        MonitorWindowLifecycle.disappeared(navigation)
        XCTAssertEqual(MonitorWindowLifecycle.visibleRoots, base)
        if base == 0 { XCTAssertFalse(navigation.isMonitorPoppedOut) }
    }
}
