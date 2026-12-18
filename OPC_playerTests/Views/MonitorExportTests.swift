//
//  MonitorExportTests.swift
//  OPC_playerTests
//
//  Copy/export text of monitored items and trends, revised-parameter labels
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class MonitorExportTests: XCTestCase {
    func test_table_hasHeaderAndEscapesServerText() {
        var item = OPCUAMonitoredItem(id: 3, subscriptionId: 9, nodeId: OPCUANodeId(namespaceIndex: 2, stringId: "Tank,1"),
                                      displayName: "=SUM(A1)")
        item.lastValue = OPCUADataValue(value: OPCUAVariant(value: 4.5, type: .double),
                                        status: OPCUAStatusCode(code: 0x4000_0000))
        let csv = MonitorExport.table([item], namespaces: [], separator: ",")
        let lines = csv.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].hasPrefix("Name,NodeId,ExpandedNodeId,Value"))
        // Formula text is defused, separators are quoted.
        XCTAssertTrue(lines[1].hasPrefix("'=SUM(A1),\"ns=2;s=Tank,1\""), lines[1])
        XCTAssertTrue(lines[1].contains("0x40000000"))
        XCTAssertTrue(lines[1].contains(",9,3,"))
    }

    func test_tabSeparated_forPasteboard() {
        let item = OPCUAMonitoredItem(id: 1, subscriptionId: 1, nodeId: OPCUANodeId(numericId: 2258), displayName: "Time")
        let text = MonitorExport.table([item], namespaces: [], separator: "\t")
        XCTAssertTrue(text.split(separator: "\n")[1].hasPrefix("Time\ti=2258\t"))
    }

    func test_trendTable_listsEverySample() {
        let t0 = Date(timeIntervalSince1970: 0)
        let text = MonitorExport.trendTable([("A", "i=1", [MonitorSample(time: t0, value: 1.25),
                                                            MonitorSample(time: t0.addingTimeInterval(1), value: 2)])])
        let lines = text.split(separator: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0], "Time,Name,NodeId,Value")
        XCTAssertTrue(lines[1].hasPrefix("1970-01-01T00:00:00.000Z,A,i=1,"))
    }

    func test_revisedText_showsRequestedOnlyWhenChanged() {
        XCTAssertFalse(SubscriptionRowView.revisedText(requested: 500, revised: 500, unit: " ms").contains("("))
        XCTAssertFalse(SubscriptionRowView.revisedText(requested: 500, revised: nil, unit: " ms").contains("("))
        let changed = SubscriptionRowView.revisedText(requested: 50, revised: 100, unit: " ms")
        XCTAssertTrue(changed.contains("100"))
        XCTAssertTrue(changed.contains("50"))
    }

    func test_statusQuality_isThreeState() {
        XCTAssertEqual(OPCUAStatusCode(code: 0).monitorQuality, .good)
        XCTAssertEqual(OPCUAStatusCode(code: 0x408F_0000).monitorQuality, .uncertain)
        XCTAssertEqual(OPCUAStatusCode(code: 0x8034_0000).monitorQuality, .bad)
    }
}
