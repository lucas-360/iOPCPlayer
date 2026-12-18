//
//  DataPointRowBuilderTests.swift
//  OPC_playerTests
//
//  Filtering, sorting and grouping of the Data Points table off the main
//  actor, and the refresh intervals for large scans
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class DataPointRowBuilderTests: XCTestCase {
    private let propertyType = OPCUANodeId(numericId: 68)
    private let parent = OPCUANodeId(namespaceIndex: 2, stringId: "Line1")

    private func item(_ name: String, property: Bool = false) -> AddressSpaceCrawler.Item {
        AddressSpaceCrawler.Item(nodeId: OPCUANodeId(namespaceIndex: 2, stringId: name), displayName: name,
                                 browseName: name, nodeClass: .variable,
                                 typeDefinition: property ? propertyType : OPCUANodeId(numericId: 63),
                                 parentId: parent, path: ["Objects", "Line1"])
    }

    private func input(_ items: [AddressSpaceCrawler.Item], details: [String: DataPointDetails] = [:],
                       query: String = "", includeProperties: Bool = false, writableOnly: Bool = false,
                       sort: DataPointSort = DataPointSort(key: .name)) -> DataPointRowBuilder.Input {
        var keys: [String: DataPointRowBuilder.Keys] = [:]
        for item in items {
            let path = item.path.joined(separator: " › ")
            keys[item.id] = DataPointRowBuilder.Keys(
                search: "\(item.displayName)\n\(item.browseName)\n\(path)\n\(item.id)".lowercased(),
                name: item.displayName.lowercased(),
                path: "\(path) › \(item.displayName)".lowercased())
        }
        return DataPointRowBuilder.Input(
            items: items, variableIndices: Array(items.indices), keys: keys, details: details,
            loggedIds: [], query: query, includeProperties: includeProperties, propertyType: propertyType,
            dataTypeFilter: nil, writableOnly: writableOnly, loggedOnly: false, customOnly: false,
            sortOrder: [sort])
    }

    func test_rows_filterSortAndPending() {
        let items = [item("Speed"), item("Alarm"), item("EURange", property: true), item("Temperature")]
        let detail = DataPointDetails(dataTypeId: "i=11", valueRank: -1, access: .readWrite, description: "")
        let output = DataPointRowBuilder.rows(input(items, details: [items[0].id: detail]),
                                              typeNames: ["i=11": "Double"])

        XCTAssertEqual(output.rows.map(\.name), ["Alarm", "Speed", "Temperature"], "properties hidden, sorted by name")
        XCTAssertEqual(output.candidates, 3)
        XCTAssertEqual(Set(output.pending), [items[1].id, items[3].id], "rows without details wait for them")
        XCTAssertEqual(output.typeCounts, ["i=11": 1])
        XCTAssertEqual(output.rows.first { $0.name == "Speed" }?.dataTypeName, "Double")
        XCTAssertEqual(output.rowIds.count, 3)
        XCTAssertEqual(output.groups.count, 1)
        XCTAssertEqual(output.groups.first?.rows.count, 3)
    }

    func test_rows_searchAndWritableFilter() {
        let items = [item("Speed"), item("SpeedLimit"), item("Alarm")]
        let writable = DataPointDetails(dataTypeId: "i=11", valueRank: -1, access: .readWrite, description: "")
        let readOnly = DataPointDetails(dataTypeId: "i=11", valueRank: -1, access: .read, description: "")
        let details = [items[0].id: writable, items[1].id: readOnly]

        let searched = DataPointRowBuilder.rows(input(items, details: details, query: "speed"), typeNames: [:])
        XCTAssertEqual(searched.rows.map(\.name), ["Speed", "SpeedLimit"])

        let writableOnly = DataPointRowBuilder.rows(input(items, details: details, writableOnly: true), typeNames: [:])
        XCTAssertEqual(writableOnly.rows.map(\.name), ["Speed"])
        XCTAssertEqual(writableOnly.candidates, 3, "candidates count before the detail filters")
        XCTAssertEqual(writableOnly.rows.first?.dataTypeName, "i=11", "an unnamed type shows its id")
    }

    func test_build_offMainActorMatchesSynchronousRows() async {
        let items = (0..<500).map { item("Node\($0)") }
        let input = input(items, sort: DataPointSort(key: .name, order: .reverse))
        let output = await DataPointRowBuilder.build(input, typeNames: [:])
        XCTAssertEqual(output.rows.map(\.id), DataPointRowBuilder.rows(input, typeNames: [:]).rows.map(\.id))
        XCTAssertEqual(output.rows.first?.name, "Node99")
    }

    func test_detailStatistics_countsTypesAndFailures() async {
        let detail = DataPointDetails(dataTypeId: "i=11", valueRank: -1, access: .read, description: "")
        let stats = await DataPointRowBuilder.detailStatistics(["a": detail, "b": detail, "c": .unavailable])
        XCTAssertEqual(stats.usage, ["i=11": 2])
        XCTAssertEqual(stats.failed, 1)
    }

    func test_refreshIntervals_scaleWithTheScan() {
        XCTAssertEqual(DataPointExplorerModel.coalescingInterval(forVariables: 5_000), .milliseconds(700))
        XCTAssertEqual(DataPointExplorerModel.coalescingInterval(forVariables: 300_000), .milliseconds(3_000))
        XCTAssertNil(DataPointExplorerModel.searchDebounce(forVariables: 5_000), "small scans filter at once")
        XCTAssertEqual(DataPointExplorerModel.searchDebounce(forVariables: 100_000), .milliseconds(250))
    }
}
