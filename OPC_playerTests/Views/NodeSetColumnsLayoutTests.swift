//
//  NodeSetColumnsLayoutTests.swift
//  OPC_playerTests
//
//  When the NodeSet Browser and Editor stack their sidebar above the node list
//

import XCTest
@testable import OPC_player

final class NodeSetColumnsLayoutTests: XCTestCase {

    func test_minimumWindow_withAppSidebar_stacks() {
        // 980 pt window minus the 250 pt app sidebar and its divider: three
        // columns would all sit at their minimum and break node ids.
        XCTAssertTrue(NodeSetColumnsMetrics.stacks(forWidth: 729))
    }

    func test_widerWindow_keepsThreeColumns() {
        // 1180 pt window minus the app sidebar.
        XCTAssertFalse(NodeSetColumnsMetrics.stacks(forWidth: 929))
    }

    func test_dockedDataMonitor_stacks() {
        // Data Monitor docked at its 260 pt minimum next to the content.
        XCTAssertTrue(NodeSetColumnsMetrics.stacks(forWidth: 468))
        // Data Monitor at its default width: the content keeps its 360 pt minimum.
        XCTAssertTrue(NodeSetColumnsMetrics.stacks(forWidth: 360))
    }

    func test_widestAppSidebar_atMinimumWindow_stacks() {
        // App sidebar dragged to its 340 pt maximum.
        XCTAssertTrue(NodeSetColumnsMetrics.stacks(forWidth: 980 - 340 - 1))
    }

    func test_threshold_coversTheColumnMinimums() {
        XCTAssertGreaterThanOrEqual(NodeSetColumnsMetrics.sideBySideWidth,
                                    NodeSetColumnsMetrics.sidebarMinWidth + NodeSetColumnsMetrics.nodeListMinWidth
                                        + NodeSetColumnsMetrics.detailMinWidth)
        XCTAssertFalse(NodeSetColumnsMetrics.stacks(forWidth: NodeSetColumnsMetrics.sideBySideWidth))
    }

    func test_stackedMinimums_fitTheDockedMonitorContent() {
        // The content keeps 360 pt next to a docked Data Monitor at the
        // minimum window size; the stacked columns must not overflow it.
        XCTAssertLessThanOrEqual(NodeSetColumnsMetrics.stackedListMinWidth
                                    + NodeSetColumnsMetrics.stackedDetailMinWidth + 1, 360)
    }
}
