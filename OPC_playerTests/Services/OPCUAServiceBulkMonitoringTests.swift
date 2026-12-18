//
//  OPCUAServiceBulkMonitoringTests.swift
//  OPC_playerTests
//
//  Stopping and moving thousands of monitored items against the in-process
//  simulation server: the result is complete and the main thread is not
//  blocked for seconds.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class OPCUAServiceBulkMonitoringTests: XCTestCase {

    private var server: OPCUASimulationServer!
    private var service: OPCUAService!
    private static let count = 5000

    override func setUp() async throws {
        try await super.setUp()
        server = OPCUASimulationServer()
        let port = UInt16(TestEnvironment.freePort())
        try server.start(onPort: port)
        service = TestEnvironment.service()
        service.persistToDatabase = false
        try await service.connect(to: "opc.tcp://localhost:\(port)", configuration: TestEnvironment.plainConfiguration)
    }

    override func tearDown() async throws {
        await service?.disconnect()
        service = nil
        server?.stop()
        server = nil
        try await super.tearDown()
    }

    func test_stopMonitoringThousandsOfItems_isCompleteAndQuick() async throws {
        let subscription = try await addItems(Self.count)
        let keep = try await service.createMonitoredItem(nodeId: OPCUANodeId(numericId: 2259), displayName: "State",
                                                         subscriptionId: subscription, samplingInterval: 1000,
                                                         queueSize: 1)
        let keys = try XCTUnwrap(service.subscriptions.first).monitoredItems.map(\.id).filter { $0 != keep.id }
        XCTAssertEqual(keys.count, Self.count)

        let ticker = MainActorTicker()
        ticker.start()
        let start = ContinuousClock.now
        try await service.deleteMonitoredItems(keys)
        let elapsed = ContinuousClock.now - start
        let gap = ticker.stop()

        XCTAssertEqual(service.subscriptions.first?.monitoredItems.map(\.id), [keep.id], "Only the other item stays")
        XCTAssertEqual(service.plan.first?.items.count, 1)
        XCTAssertLessThan(elapsed, .seconds(4), "Stopping \(Self.count) items took \(elapsed)")
        XCTAssertLessThan(gap, 2.0, "The main thread was blocked for \(gap) s")
    }

    /// All items watch one node: the move creates a single item in the
    /// target and removes every source.
    func test_moveThousandsOfItems_isCompleteAndQuick() async throws {
        let source = try await addItems(Self.count)
        let target = try await service.createSubscription(publishingInterval: 500)
        let keys = try XCTUnwrap(service.subscriptions.first { $0.id == source }).monitoredItems.map(\.id)

        let ticker = MainActorTicker()
        ticker.start()
        let results = try await service.moveMonitoredItems(keys, to: target)
        let gap = ticker.stop()

        XCTAssertEqual(results.filter { (try? $0.get()) != nil }.count, keys.count)
        XCTAssertEqual(service.subscriptions.first { $0.id == source }?.monitoredItems.count, 0)
        XCTAssertEqual(service.subscriptions.first { $0.id == target }?.monitoredItems.count, 1)
        XCTAssertLessThan(gap, 2.0, "The main thread was blocked for \(gap) s")
    }

    // Helpers

    private func addItems(_ count: Int) async throws -> UInt32 {
        let subscription = try await service.createSubscription(publishingInterval: 1000)
        let requests = (0..<count).map {
            MonitoredItemRequest(nodeId: OPCUANodeId(numericId: 2258), displayName: "Item \($0)",
                                 samplingInterval: 1000, queueSize: 1)
        }
        let results = try await service.createMonitoredItems(requests, subscriptionId: subscription)
        XCTAssertEqual(results.filter { (try? $0.get()) != nil }.count, count)
        return subscription
    }
}
