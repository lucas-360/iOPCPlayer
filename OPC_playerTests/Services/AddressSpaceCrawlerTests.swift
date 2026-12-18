//
//  AddressSpaceCrawlerTests.swift
//  OPC_playerTests
//
//  Batched crawl, shared method nodes, retries, limits, resume and honest
//  incomplete-scan reporting (in-memory address space, no server)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

/// In-memory address space for the crawler.
@MainActor
final class FakeAddressSpace: AddressSpaceBrowsing {
    struct Failure: LocalizedError {
        var errorDescription: String? { "BadTimeout" }
    }

    var children: [String: [CrawlReference]] = [:]
    /// Failures left per node before it answers.
    var failuresLeft: [String: Int] = [:]
    var crawlerIsConnected = true
    var crawlerBatchSize = 3
    private(set) var requests: [[OPCUANodeId]] = []
    /// The session drops on this request (1-based).
    var dropOnRequest: Int?
    /// Requests with more nodes fail as a whole (a limit the server enforces
    /// without reporting it): every slot carries the same error.
    var enforcedNodesPerRequest: Int?

    func add(_ parent: OPCUANodeId, _ child: OPCUANodeId, _ name: String, _ nodeClass: OPCUANodeClass,
             type: OPCUANodeId? = nil) {
        children[parent.toString(), default: []].append(
            CrawlReference(nodeId: child, browseName: "2:\(name)", displayName: name,
                           nodeClass: nodeClass, typeDefinition: type))
    }

    func crawlerBrowse(_ nodes: [OPCUANodeId], limitPerNode: Int) async -> [Result<CrawlBrowseResult, any Error>] {
        requests.append(nodes)
        if let drop = dropOnRequest, requests.count == drop {
            crawlerIsConnected = false
        }
        if let limit = enforcedNodesPerRequest, nodes.count > limit {
            return nodes.map { _ in .failure(Failure()) }
        }
        return nodes.map { node in
            let key = node.toString()
            guard crawlerIsConnected else { return .failure(Failure()) }
            if let left = failuresLeft[key], left > 0 {
                failuresLeft[key] = left - 1
                return .failure(Failure())
            }
            let refs = children[key] ?? []
            return .success(CrawlBrowseResult(references: Array(refs.prefix(limitPerNode)),
                                              truncated: refs.count > limitPerNode))
        }
    }
}

@MainActor
final class AddressSpaceCrawlerTests: XCTestCase {
    private func node(_ id: UInt32) -> OPCUANodeId { OPCUANodeId(namespaceIndex: 2, numericId: id) }

    private func makeCrawler() -> AddressSpaceCrawler {
        let crawler = AddressSpaceCrawler()
        crawler.retryDelay = .zero
        return crawler
    }

    private func options(maxNodes: Int = 1000, maxDepth: Int = 14) -> AddressSpaceCrawler.Options {
        var options = AddressSpaceCrawler.Options()
        options.maxNodes = maxNodes
        options.maxDepth = maxDepth
        return options
    }

    private func waitUntilIdle(_ crawler: AddressSpaceCrawler, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<2000 where crawler.isRunning {
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertFalse(crawler.isRunning, "crawl did not finish", file: file, line: line)
    }

    /// Objects > Pump1, Pump2 (instances of one type) sharing the method node Start.
    private func pumps() -> (FakeAddressSpace, method: OPCUANodeId) {
        let space = FakeAddressSpace()
        let start = node(900)
        space.add(.objects, node(1), "Pump1", .object, type: node(500))
        space.add(.objects, node(2), "Pump2", .object, type: node(500))
        space.add(node(1), start, "Start", .method)
        space.add(node(2), start, "Start", .method)
        space.add(node(1), node(11), "Speed", .variable)
        space.add(node(2), node(21), "Speed", .variable)
        return (space, start)
    }

    func test_sharedMethodNode_listedForEveryInstance() async {
        let (space, start) = pumps()
        let crawler = makeCrawler()
        crawler.start(options: options(), expand: [.object], browser: space)
        await waitUntilIdle(crawler)

        let methods = crawler.items.filter { $0.nodeClass == .method }
        XCTAssertEqual(methods.count, 2)
        XCTAssertEqual(Set(methods.map(\.parentId)), [node(1), node(2)])
        XCTAssertEqual(Set(methods.map(\.id)), [
            AddressSpaceCrawler.Item.methodKey(object: node(1), method: start),
            AddressSpaceCrawler.Item.methodKey(object: node(2), method: start)
        ])

        let index = MethodExplorerModel.buildIndex(crawler.items, programTypes: [:])
        XCTAssertEqual(index.groups.count, 2)
        XCTAssertEqual(index.methodsById.count, 2)
        XCTAssertTrue(crawler.isComplete)
    }

    func test_programsInstances_keepTheirStateMachineMethods() async {
        let space = FakeAddressSpace()
        let programType = node(600)
        let folder = node(3)
        space.add(.objects, folder, "Programs", .object)
        for (index, id) in [UInt32(31), 32, 33].enumerated() {
            space.add(folder, node(id), "Program\(index + 1)", .object, type: programType)
            space.add(node(id), node(950), "Start", .method)
            space.add(node(id), node(951), "Halt", .method)
        }
        let crawler = makeCrawler()
        crawler.start(options: options(), expand: [.object], browser: space)
        await waitUntilIdle(crawler)

        let index = MethodExplorerModel.buildIndex(crawler.items, programTypes: [programType.toString(): true])
        XCTAssertEqual(index.programs.count, 3)
        XCTAssertTrue(index.programs.allSatisfy { $0.methods.count == 2 })
    }

    func test_cycleAndDiamond_visitEveryNodeOnce() async {
        let space = FakeAddressSpace()
        // Objects > A > B > A (cycle) and A > C, B > D, C > D (diamond).
        space.add(.objects, node(1), "A", .object)
        space.add(node(1), node(2), "B", .object)
        space.add(node(2), node(1), "A", .object)
        space.add(node(1), node(3), "C", .object)
        space.add(node(2), node(4), "D", .object)
        space.add(node(3), node(4), "D", .object)
        let crawler = makeCrawler()
        crawler.start(options: options(), expand: [.object], browser: space)
        await waitUntilIdle(crawler)

        let found = crawler.items.map(\.nodeId)
        XCTAssertEqual(found.count, Set(found).count, "Every node is listed once")
        XCTAssertEqual(Set(found), [node(1), node(2), node(3), node(4)])
        let browsed = space.requests.flatMap { $0 }
        XCTAssertEqual(browsed.count, Set(browsed).count, "No node is browsed twice")
        XCTAssertTrue(crawler.isComplete)
    }

    func test_paths_followTheFirstRouteAndFallBackToTheBrowseName() async throws {
        let space = FakeAddressSpace()
        space.add(.objects, node(1), "Line", .object)
        space.add(node(1), node(2), "Pump", .object)
        space.children[node(2).toString(), default: []].append(
            CrawlReference(nodeId: node(3), browseName: "2:Speed", displayName: "", nodeClass: .variable,
                           typeDefinition: nil))
        let crawler = makeCrawler()
        crawler.start(options: options(), expand: [.object], browser: space)
        await waitUntilIdle(crawler)

        let speed = try XCTUnwrap(crawler.items.first { $0.nodeId == node(3) })
        XCTAssertEqual(speed.parentId, node(2))
        XCTAssertEqual(speed.pathString, "Objects › Line › Pump")
        XCTAssertEqual(speed.displayName, "2:Speed", "An empty DisplayName falls back to the BrowseName")
        XCTAssertEqual(crawler.items.first { $0.nodeId == node(1) }?.path, ["Objects"])
    }

    func test_browse_isBatched() async {
        let space = FakeAddressSpace()
        for id in UInt32(1)...7 { space.add(.objects, node(id), "Object\(id)", .object) }
        space.crawlerBatchSize = 3
        let crawler = makeCrawler()
        crawler.start(options: options(), expand: [.object], browser: space)
        await waitUntilIdle(crawler)

        // Root, then the 7 children in waves of 3, 3 and 1.
        XCTAssertEqual(space.requests.map(\.count), [1, 3, 3, 1])
        XCTAssertEqual(crawler.visitedCount, 8)
        XCTAssertTrue(crawler.isComplete)
    }

    /// A server that enforces a lower per-request limit than it reports: the
    /// crawler shrinks its waves instead of charging every node a failure.
    func test_hiddenRequestLimit_shrinksWavesWithoutNodeFailures() async {
        let space = FakeAddressSpace()
        for id in UInt32(1)...20 { space.add(.objects, node(id), "Object\(id)", .object) }
        space.crawlerBatchSize = 8
        space.enforcedNodesPerRequest = 3
        let crawler = makeCrawler()
        crawler.start(options: options(), expand: [.object], browser: space)
        await waitUntilIdle(crawler)

        XCTAssertTrue(crawler.failedNodes.isEmpty, "a whole-request failure is no node failure")
        XCTAssertEqual(crawler.items.count, 20)
        XCTAssertEqual(crawler.visitedCount, 21)
        XCTAssertTrue(crawler.isComplete)
        let rejected = space.requests.filter { $0.count > 3 }.count
        XCTAssertLessThanOrEqual(rejected, 4, "regrowth must back off on a hidden limit")
    }

    /// A stretch of nodes that all fail on their own still ends as per-node
    /// failures, and the waves grow back to the batch size afterwards.
    func test_wholeWaveOfBadNodes_failsPerNodeAndWaveSizeRecovers() async {
        let space = FakeAddressSpace()
        for id in UInt32(1)...40 { space.add(.objects, node(id), "Object\(id)", .object) }
        for id in UInt32(1)...4 { space.failuresLeft[node(id).toString()] = 100 }
        space.crawlerBatchSize = 4
        let crawler = makeCrawler()
        crawler.start(options: options(), expand: [.object], browser: space)
        await waitUntilIdle(crawler)

        XCTAssertEqual(crawler.failedNodes.keys.sorted(), (UInt32(1)...4).map { node($0).toString() }.sorted())
        XCTAssertEqual(crawler.items.count, 40)
        XCTAssertEqual(ExplorerScanIssue.issues(of: crawler), [.failed(4)])
        guard let firstSingle = space.requests.firstIndex(where: { $0.count == 1 && $0 != [.objects] }) else {
            return XCTFail("the wave never shrank")
        }
        XCTAssertTrue(space.requests[firstSingle...].contains { $0.count == 4 }, "wave size did not recover")
    }

    func test_transientFailure_isRetried() async {
        let space = FakeAddressSpace()
        space.add(.objects, node(1), "Line", .object)
        space.add(node(1), node(10), "Value", .variable)
        space.failuresLeft[node(1).toString()] = 1
        let crawler = makeCrawler()
        crawler.start(options: options(), expand: [.object, .variable], browser: space)
        await waitUntilIdle(crawler)

        XCTAssertTrue(crawler.items.contains { $0.nodeId == node(10) })
        XCTAssertTrue(crawler.failedNodes.isEmpty)
        XCTAssertTrue(crawler.isComplete)
    }

    func test_permanentFailure_isReportedAndCanBeRetried() async {
        let space = FakeAddressSpace()
        space.add(.objects, node(1), "Line", .object)
        space.add(node(1), node(10), "Value", .variable)
        space.failuresLeft[node(1).toString()] = 10
        let crawler = makeCrawler()
        crawler.start(options: options(), expand: [.object], browser: space)
        await waitUntilIdle(crawler)

        XCTAssertEqual(crawler.failedNodes.keys.sorted(), [node(1).toString()])
        XCTAssertFalse(crawler.isComplete)
        XCTAssertEqual(ExplorerScanIssue.issues(of: crawler), [.failed(1)])

        space.failuresLeft = [:]
        crawler.retryFailed(browser: space)
        await waitUntilIdle(crawler)
        XCTAssertTrue(crawler.items.contains { $0.nodeId == node(10) })
        XCTAssertTrue(crawler.isComplete)
    }

    func test_depthLimit_isReportedAndScanDeeperContinues() async {
        let space = FakeAddressSpace()
        space.add(.objects, node(1), "A", .object)
        space.add(node(1), node(2), "B", .object)
        space.add(node(2), node(3), "C", .object)
        space.add(node(3), node(4), "Deep", .variable)
        let crawler = makeCrawler()
        crawler.start(options: options(maxDepth: 2), expand: [.object, .variable], browser: space)
        await waitUntilIdle(crawler)

        XCTAssertGreaterThan(crawler.depthLimitedCount, 0)
        XCTAssertFalse(crawler.isComplete)
        XCTAssertFalse(crawler.items.contains { $0.nodeId == node(4) })

        crawler.retryFailed(browser: space, deeper: 4)
        await waitUntilIdle(crawler)
        XCTAssertTrue(crawler.items.contains { $0.nodeId == node(4) })
        XCTAssertTrue(crawler.isComplete)
    }

    func test_nodeLimit_stopsAndResumeContinues() async {
        let space = FakeAddressSpace()
        for id in UInt32(1)...5 {
            space.add(.objects, node(id), "Object\(id)", .object)
            space.add(node(id), node(100 + id), "Value\(id)", .variable)
        }
        space.crawlerBatchSize = 1
        let crawler = makeCrawler()
        crawler.start(options: options(maxNodes: 3), expand: [.object], browser: space)
        await waitUntilIdle(crawler)

        XCTAssertEqual(crawler.stopReason, .nodeLimit)
        XCTAssertEqual(crawler.visitedCount, 3)
        XCTAssertTrue(crawler.canResume)
        XCTAssertTrue(crawler.wasTruncated)
        XCTAssertEqual(ExplorerScanIssue.issues(of: crawler), [.nodeLimit(3)])

        crawler.resume(browser: space, extraNodes: 100)
        await waitUntilIdle(crawler)
        XCTAssertNil(crawler.stopReason)
        XCTAssertEqual(crawler.items.filter { $0.nodeClass == .variable }.count, 5)
        XCTAssertTrue(crawler.isComplete)
    }

    func test_truncatedBrowse_isReported() async {
        let space = FakeAddressSpace()
        for id in UInt32(1)...5 { space.add(.objects, node(id), "Tag\(id)", .variable) }
        let crawler = makeCrawler()
        crawler.maxReferencesPerNode = 2
        crawler.start(options: options(), expand: [.object], browser: space)
        await waitUntilIdle(crawler)

        XCTAssertEqual(crawler.truncatedNodeCount, 1)
        XCTAssertEqual(crawler.items.count, 2)
        XCTAssertFalse(crawler.isComplete)
        XCTAssertEqual(ExplorerScanIssue.issues(of: crawler), [.truncated(1)])
    }

    func test_connectionLoss_interruptsWithoutFailuresAndResumes() async {
        let space = FakeAddressSpace()
        for id in UInt32(1)...4 {
            space.add(.objects, node(id), "Object\(id)", .object)
            space.add(node(id), node(100 + id), "Value\(id)", .variable)
        }
        space.crawlerBatchSize = 2
        space.dropOnRequest = 2
        let crawler = makeCrawler()
        crawler.start(options: options(), expand: [.object], browser: space)
        await waitUntilIdle(crawler)

        XCTAssertEqual(crawler.stopReason, .interrupted)
        XCTAssertTrue(crawler.failedNodes.isEmpty, "a dropped session is no node failure")
        XCTAssertTrue(crawler.canResume)

        space.crawlerIsConnected = true
        space.dropOnRequest = nil
        crawler.resume(browser: space)
        await waitUntilIdle(crawler)
        XCTAssertEqual(crawler.items.filter { $0.nodeClass == .variable }.count, 4)
        XCTAssertTrue(crawler.isComplete)
    }

    func test_requireExpansion_browsesCollectedVariablesWithoutRescan() async {
        let space = FakeAddressSpace()
        space.add(.objects, node(1), "Drive", .object)
        space.add(node(1), node(10), "Recipe", .variable)
        space.add(node(10), node(11), "Speed", .variable)
        let crawler = makeCrawler()
        crawler.start(options: options(), expand: [.object], browser: space)
        await waitUntilIdle(crawler)
        XCTAssertFalse(crawler.items.contains { $0.nodeId == node(11) })
        let generation = crawler.generation

        crawler.requireExpansion([.variable], browser: space)
        await waitUntilIdle(crawler)
        XCTAssertTrue(crawler.items.contains { $0.nodeId == node(11) })
        XCTAssertEqual(crawler.generation, generation, "same scan, extended")
        XCTAssertTrue(crawler.isComplete)
    }

    func test_cancel_keepsFoundNodesAndReportsIncomplete() async {
        let space = FakeAddressSpace()
        for id in UInt32(1)...3 { space.add(.objects, node(id), "Object\(id)", .object) }
        let crawler = makeCrawler()
        crawler.start(options: options(), expand: [.object], browser: space)
        crawler.cancel()

        XCTAssertFalse(crawler.isRunning)
        XCTAssertEqual(crawler.stopReason, .cancelled)
        XCTAssertFalse(crawler.isComplete)
        XCTAssertTrue(crawler.canResume)

        crawler.resume(browser: space)
        await waitUntilIdle(crawler)
        XCTAssertEqual(crawler.items.count, 3)
        XCTAssertTrue(crawler.isComplete)
    }

    func test_serverObject_isNotExpanded() async {
        let space = FakeAddressSpace()
        let server = OPCUANodeId(numericId: 2253)
        space.add(.objects, server, "Server", .object)
        space.add(server, OPCUANodeId(numericId: 2256), "ServerStatus", .variable)
        let crawler = makeCrawler()
        crawler.start(options: options(), expand: [.object, .variable], browser: space)
        await waitUntilIdle(crawler)

        XCTAssertFalse(crawler.items.contains { $0.nodeId == OPCUANodeId(numericId: 2256) })
        XCTAssertTrue(crawler.isComplete)
    }

    /// A retry waiting in its backoff belongs to the old scan: a restart
    /// with another root must never browse it.
    func test_retryBackoff_doesNotLeakIntoNewScan() async {
        let space = FakeAddressSpace()
        space.crawlerBatchSize = 1
        space.add(.objects, node(1), "Old", .object)
        space.failuresLeft[node(1).toString()] = 1
        // The new scan stays busy with its own retries while the old backoff ends.
        space.add(node(7), node(8), "New", .object)
        space.failuresLeft[node(8).toString()] = 2
        let crawler = AddressSpaceCrawler()
        crawler.retryDelay = .milliseconds(150)
        crawler.start(options: options(), expand: [.object], browser: space)
        for _ in 0..<500 where space.requests.count < 2 {
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(space.requests.count, 2, "Old failed once and waits for its retry")

        var newRoot = options()
        newRoot.root = node(7)
        newRoot.rootName = "Seven"
        crawler.start(options: newRoot, expand: [.object], browser: space)
        let firstOfNewScan = space.requests.count
        for _ in 0..<1000 where crawler.isRunning {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(crawler.isRunning)
        let newRequests = space.requests[firstOfNewScan...].flatMap { $0 }
        XCTAssertFalse(newRequests.contains(node(1)), "a node of the old scan was browsed again")
        XCTAssertFalse(crawler.items.contains { $0.nodeId == node(1) })
        XCTAssertEqual(crawler.pendingCount, 0)
    }
}
