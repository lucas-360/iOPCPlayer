//
//  AddressSpaceCrawlerServerTests.swift
//  OPC_playerTests
//
//  The crawler against the in-process simulation server (OPCUAService adapter)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
import Darwin
@testable import OPC_player

@MainActor
final class AddressSpaceCrawlerServerTests: XCTestCase {
    private var server: OPCUASimulationServer!
    private var service: OPCUAService!

    override func setUp() async throws {
        try await super.setUp()
        server = OPCUASimulationServer()
        let port = try Self.freePort()
        try server.start(onPort: port)
        service = TestEnvironment.service()
        service.persistToDatabase = false
        var config = OPCUAClientConfiguration()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        try await service.connect(to: "opc.tcp://localhost:\(port)", configuration: config)
    }

    override func tearDown() async throws {
        await service?.disconnect()
        service = nil
        server?.stop()
        server = nil
        try await super.tearDown()
    }

    private func waitUntilIdle(_ crawler: AddressSpaceCrawler) async {
        for _ in 0..<3000 where crawler.isRunning {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(crawler.isRunning, "crawl did not finish")
    }

    func test_crawl_coversObjectsWithoutGaps() async {
        let crawler = AddressSpaceCrawler()
        var options = AddressSpaceCrawler.Options()
        options.maxNodes = 50_000
        crawler.start(options: options, expand: [.object, .variable], browser: service)
        await waitUntilIdle(crawler)

        XCTAssertGreaterThan(crawler.visitedCount, 1)
        XCTAssertTrue(crawler.failedNodes.isEmpty, "\(crawler.failedNodes)")
        XCTAssertNil(crawler.stopReason)
        XCTAssertFalse(crawler.items.isEmpty)
        // Server diagnostics stay out (i=2253 is not expanded).
        XCTAssertFalse(crawler.items.contains { $0.parentId == OPCUANodeId(numericId: 2253) })
    }

    func test_crawl_methodsOnly_doesNotBrowseVariables() async {
        let objectsOnly = AddressSpaceCrawler()
        objectsOnly.start(options: AddressSpaceCrawler.Options(), expand: [.object], browser: service)
        await waitUntilIdle(objectsOnly)

        let everything = AddressSpaceCrawler()
        everything.start(options: AddressSpaceCrawler.Options(), expand: [.object, .variable], browser: service)
        await waitUntilIdle(everything)

        XCTAssertLessThanOrEqual(objectsOnly.visitedCount, everything.visitedCount)
        XCTAssertEqual(objectsOnly.items.filter { $0.nodeClass == .method }.count,
                       everything.items.filter { $0.nodeClass == .method }.count)
    }

    /// One multi-node Browse per wave: results 1:1 with the input, an
    /// unknown node fails alone, the limit sets `truncated`.
    func test_crawlerBrowse_isOneToOne_perNodeFailure_truncated() async throws {
        let unknown = OPCUANodeId(namespaceIndex: 1, stringId: "Crawler.Missing")
        let results = await service.crawlerBrowse([.objects, unknown, .objects], limitPerNode: 1)
        XCTAssertEqual(results.count, 3)
        let objects = try results[0].get()
        XCTAssertEqual(objects.references.count, 1)
        XCTAssertTrue(objects.truncated, "Objects has more than one child")
        guard case .failure = results[1] else { return XCTFail("the unknown node must fail alone") }
        XCTAssertEqual(try results[2].get().references.count, 1)
        let none = await service.crawlerBrowse([], limitPerNode: 10)
        XCTAssertTrue(none.isEmpty)
    }

    /// Nodes cut at the per-node limit make the report honest: not complete.
    func test_crawl_perNodeLimit_reportsTruncatedNodes() async {
        let crawler = AddressSpaceCrawler()
        crawler.maxReferencesPerNode = 1
        crawler.start(options: AddressSpaceCrawler.Options(), expand: [.object, .variable], browser: service)
        await waitUntilIdle(crawler)

        XCTAssertGreaterThan(crawler.truncatedNodeCount, 0)
        XCTAssertFalse(crawler.isComplete)
        XCTAssertTrue(ExplorerScanIssue.issues(of: crawler).contains(.truncated(crawler.truncatedNodeCount)))
    }

    private static func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw XCTSkip("No socket available") }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else { throw XCTSkip("Could not reserve a port") }
        return UInt16(bigEndian: addr.sin_port)
    }
}
