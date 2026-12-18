//
//  WorkspaceTestsItemList.swift
//  OPC_playerTests
//
//  Item list import/export: CSV variants (separators, quoting, header,
//  decimal comma), formula safety, JSON shapes and limits.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

final class WorkspaceTestsItemList: XCTestCase {
    private func parse(_ text: String) throws -> WorkspaceItemList.ParseResult {
        try WorkspaceItemList.parse(Data(text.utf8))
    }

    func test_plainNodeIdList_withoutHeader() throws {
        let result = try parse("ns=2;s=A\nnsu=urn:x;i=5\n\n# comment\nsvr=0;ns=3;g=09087E75-8E5E-499B-954F-F2A9603DB28A\ni=2258\n")
        XCTAssertEqual(result.entries.map(\.nodeId),
                       ["ns=2;s=A", "nsu=urn:x;i=5", "svr=0;ns=3;g=09087E75-8E5E-499B-954F-F2A9603DB28A", "i=2258"],
                       "The ';' inside a NodeId is no separator")
        XCTAssertTrue(result.problems.isEmpty)
    }

    func test_semicolonCSV_withUnquotedNodeIds() throws {
        let result = try parse("NodeId;DisplayName\nns=2;s=Pump;Pumpe 1\nnsu=urn:a;i=4;Ventil\n")
        XCTAssertEqual(result.entries.map(\.nodeId), ["ns=2;s=Pump", "nsu=urn:a;i=4"])
        XCTAssertEqual(result.entries.map(\.displayName), ["Pumpe 1", "Ventil"])
    }

    func test_headerWithSemicolonsAndDecimalComma() throws {
        let csv = """
        \u{FEFF}NodeId;DisplayName;SamplingInterval;QueueSize;Trigger;DeadbandType;DeadbandValue;MonitoringMode
        "ns=2;s=Line1.Temp";Temperatur;250,5;10;StatusValueTimestamp;Absolute;0,25;Sampling
        "nsu=urn:plant;i=7";;;;;;;
        """
        let result = try parse(csv)
        XCTAssertEqual(result.entries.count, 2)
        let first = result.entries[0]
        XCTAssertEqual(first.nodeId, "ns=2;s=Line1.Temp")
        XCTAssertEqual(first.displayName, "Temperatur")
        XCTAssertEqual(first.samplingInterval, 250.5)
        XCTAssertEqual(first.queueSize, 10)
        XCTAssertEqual(first.trigger, .statusValueTimestamp)
        XCTAssertEqual(first.deadbandType, .absolute)
        XCTAssertEqual(first.deadbandValue, 0.25)
        XCTAssertEqual(first.monitoringMode, .sampling)
        let second = result.entries[1]
        XCTAssertEqual(second.nodeId, "nsu=urn:plant;i=7")
        XCTAssertNil(second.displayName)
        let item = second.item(defaultSampling: 100, defaultQueue: 1)
        XCTAssertEqual(item.samplingInterval, 100)
        XCTAssertEqual(item.queueSize, 1)
        XCTAssertEqual(item.monitoringMode, .reporting)
    }

    func test_commaCSV_quotedCellsWithSeparatorsQuotesAndNewlines() throws {
        let csv = "NodeId,DisplayName\r\n\"ns=2;s=A,B\",\"Say \"\"hi\"\"\nsecond line\"\r\ni=85,Objects\r\n"
        let result = try parse(csv)
        XCTAssertEqual(result.entries.map(\.nodeId), ["ns=2;s=A,B", "i=85"])
        XCTAssertEqual(result.entries.first?.displayName, "Say \"hi\"\nsecond line")
    }

    func test_formulaSafety_exportGuardsAndImportRemovesTheGuard() throws {
        let entries = [WorkspaceItemListEntry(nodeId: "ns=2;s=X", displayName: "=HYPERLINK(\"http://evil\")",
                                              samplingInterval: 100, queueSize: 1),
                       WorkspaceItemListEntry(nodeId: "i=2258", displayName: "-5 offset")]
        let csv = WorkspaceItemList.csv(entries)
        XCTAssertTrue(csv.contains("\"'=HYPERLINK(\"\"http://evil\"\")\""), "The formula is defused for spreadsheets")
        XCTAssertTrue(csv.contains("'-5 offset"))
        XCTAssertFalse(csv.contains(",=HYPERLINK"))

        let back = try parse(csv)
        XCTAssertEqual(back.entries.map(\.displayName), ["=HYPERLINK(\"http://evil\")", "-5 offset"],
                       "Only the guard is removed; the text stays text")
        XCTAssertEqual(back.entries.first?.samplingInterval, 100)
    }

    func test_csvRoundTrip_keepsAllSettings() throws {
        let entries = [WorkspaceItemListEntry(nodeId: "nsu=urn:a;s=B", displayName: "B", samplingInterval: 50,
                                              queueSize: 3, discardOldest: false, trigger: .status,
                                              deadbandType: .percent, deadbandValue: 1.5, monitoringMode: .disabled)]
        XCTAssertEqual(try parse(WorkspaceItemList.csv(entries)).entries, entries)
        XCTAssertEqual(try WorkspaceItemList.parse(try WorkspaceItemList.json(entries)).entries, entries)
    }

    func test_jsonShapes() throws {
        XCTAssertEqual(try parse(#"["i=85", "ns=1;s=X"]"#).entries.map(\.nodeId), ["i=85", "ns=1;s=X"])
        XCTAssertEqual(try parse(#"{"items":[{"nodeId":"i=85","displayName":"Objects"}]}"#).entries.first?.displayName,
                       "Objects")
        let workspace = WorkspaceDocument(servers: [WorkspaceServer(
            connection: WorkspaceConnection(url: "opc.tcp://a"),
            subscriptions: [WorkspaceSubscription(publishingInterval: 100, items: [
                WorkspaceItem(nodeId: "i=2258", displayName: "CurrentTime", samplingInterval: 100, queueSize: 1)])])])
        XCTAssertEqual(try WorkspaceItemList.parse(try workspace.encoded()).entries.map(\.nodeId), ["i=2258"],
                       "A workspace file works as an item list too")
    }

    func test_rowsWithoutNodeIdAreReported_emptyAndHugeFilesRefused() throws {
        let result = try parse("NodeId,DisplayName\n,NoId\ni=85,Objects\n")
        XCTAssertEqual(result.entries.count, 1)
        XCTAssertEqual(result.problems.count, 1)

        XCTAssertThrowsError(try parse("NodeId,DisplayName\n")) { error in
            XCTAssertEqual(error as? WorkspaceItemListError, .empty)
        }
        let huge = (0...WorkspaceItemList.maxEntries).map { "i=\($0)" }.joined(separator: "\n")
        XCTAssertThrowsError(try parse(huge)) { error in
            XCTAssertEqual(error as? WorkspaceItemListError, .tooLarge(WorkspaceItemList.maxEntries))
        }
    }

    func test_separatorDetection() {
        XCTAssertEqual(WorkspaceItemList.detectSeparator("a;b;c\n1,2"), ";")
        XCTAssertEqual(WorkspaceItemList.detectSeparator("a\tb\n"), "\t")
        XCTAssertEqual(WorkspaceItemList.detectSeparator("\"x;y\",b\n"), ",", "Quoted separators don't count")
        XCTAssertEqual(WorkspaceItemList.detectSeparator("i=85\n"), ",")
        XCTAssertEqual(WorkspaceItemList.detectSeparator("ns=2;s=A\n"), ",", "A NodeId's ';' doesn't count")
        XCTAssertEqual(WorkspaceItemList.detectSeparator("ns=2;s=A;Name\n"), ";")
    }
}
