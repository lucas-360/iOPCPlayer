//
//  DataPointExplorerRebuildTests.swift
//  OPC_playerTests
//
//  Table rows of the Data Points window computed in the background: rows of
//  a replaced scan never come back, and the last filter the user set wins
//  (in-memory address space, no server)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class DataPointExplorerRebuildTests: XCTestCase {
    private func node(_ id: UInt32) -> OPCUANodeId { OPCUANodeId(namespaceIndex: 2, numericId: id) }

    private func makeCrawler() -> AddressSpaceCrawler {
        let crawler = AddressSpaceCrawler()
        crawler.retryDelay = .zero
        return crawler
    }

    private func options() -> AddressSpaceCrawler.Options {
        var options = AddressSpaceCrawler.Options()
        options.maxNodes = 1000
        return options
    }

    /// Objects > Folder > `count` variables named `prefix`1 … `prefix`count.
    private func space(prefix: String, folder: UInt32, firstId: UInt32, count: Int) -> FakeAddressSpace {
        let space = FakeAddressSpace()
        space.crawlerBatchSize = 100
        space.add(.objects, node(folder), "\(prefix)Folder", .object)
        for index in 0..<count {
            space.add(node(folder), node(firstId + UInt32(index)), "\(prefix)\(index + 1)", .variable)
        }
        return space
    }

    private func waitUntilIdle(_ crawler: AddressSpaceCrawler, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<2000 where crawler.isRunning {
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertFalse(crawler.isRunning, "crawl did not finish", file: file, line: line)
    }

    /// Polls until `condition` holds; `check` runs on every poll.
    private func waitFor(_ condition: () -> Bool, check: () -> Void = {},
                         file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<1000 {
            check()
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("condition not reached", file: file, line: line)
    }

    func test_rowsOfAReplacedScan_neverComeBack() async {
        let crawler = makeCrawler()
        let model = DataPointExplorerModel(crawler: crawler)
        let old = space(prefix: "Old", folder: 1, firstId: 1000, count: 3000)
        crawler.start(options: options(), expand: [.object], browser: old)
        await waitUntilIdle(crawler)
        model.itemsDidChange(finished: true)
        await waitFor({ model.rows.count == 3000 })
        let oldIds = Set(model.rows.map(\.id))

        // A rebuild of the old scan is under way when another server replaces it.
        model.itemsDidChange(finished: true)
        await Task.yield()
        let new = space(prefix: "New", folder: 2, firstId: 9000, count: 5)
        crawler.start(options: options(), expand: [.object], browser: new)
        model.reset()

        let noOldRows = { XCTAssertTrue(model.rows.allSatisfy { !oldIds.contains($0.id) }, "row of the old scan") }
        await waitUntilIdle(crawler)
        model.itemsDidChange(finished: true)
        await waitFor({ model.rows.count == 5 }, check: noOldRows)
        try? await Task.sleep(for: .milliseconds(100))
        noOldRows()
        XCTAssertEqual(Set(model.rows.map(\.name)), ["New1", "New2", "New3", "New4", "New5"])
    }

    func test_scanRestarted_listsOnlyTheNewScan() async {
        let crawler = makeCrawler()
        let model = DataPointExplorerModel(crawler: crawler)
        crawler.start(options: options(), expand: [.object], browser: space(prefix: "Old", folder: 1, firstId: 1000, count: 500))
        await waitUntilIdle(crawler)
        model.itemsDidChange(finished: true)
        await waitFor({ model.rows.count == 500 })

        model.itemsDidChange(finished: true)
        crawler.start(options: options(), expand: [.object], browser: space(prefix: "New", folder: 2, firstId: 9000, count: 4))
        model.scanRestarted()
        await waitUntilIdle(crawler)
        model.itemsDidChange(finished: true)

        await waitFor({ model.rows.count == 4 })
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(Set(model.rows.map(\.name)), ["New1", "New2", "New3", "New4"])
    }

    func test_quickFilterChanges_showTheLastFilter() async {
        let crawler = makeCrawler()
        let model = DataPointExplorerModel(crawler: crawler)
        let fake = space(prefix: "Alpha", folder: 1, firstId: 1000, count: 50)
        fake.add(.objects, node(2), "Other", .object)
        for index in 0..<50 {
            fake.add(node(2), node(5000 + UInt32(index)), "Beta\(index + 1)", .variable)
        }
        crawler.start(options: options(), expand: [.object], browser: fake)
        await waitUntilIdle(crawler)
        model.itemsDidChange(finished: true)
        await waitFor({ model.rows.count == 100 })

        model.searchText = "alp"
        await Task.yield()
        model.searchText = "beta"
        await Task.yield()
        model.searchText = "alpha1"

        // Alpha1 and Alpha10 … Alpha19.
        await waitFor({ model.rows.count == 11 })
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(model.rows.count, 11)
        XCTAssertTrue(model.rows.allSatisfy { $0.name.lowercased().contains("alpha1") })
    }
}
