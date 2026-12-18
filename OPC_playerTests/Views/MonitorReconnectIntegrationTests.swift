//
//  MonitorReconnectIntegrationTests.swift
//  OPC_playerTests
//
//  MonitorSessionStore attached to a real OPCUAService (in-process simulation
//  server on a free port): the @Published order of a manual reconnect must
//  leave the pause snapshot and the event log in place.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Darwin
import XCTest
@testable import OPC_player

@MainActor
final class MonitorReconnectIntegrationTests: XCTestCase {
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

    func test_manualReconnect_keepsPauseSnapshotAndEventLog() async throws {
        let store = MonitorSessionStore(refreshInterval: .zero)
        store.attach(to: service)
        let currentTime = OPCUANodeId(numericId: 2258)
        let subscriptionId = try await service.createSubscription(publishingInterval: 100)
        _ = try await service.createMonitoredItem(nodeId: currentTime, displayName: "CurrentTime",
                                                  subscriptionId: subscriptionId, samplingInterval: 100, queueSize: 1)
        try await waitUntil { store.items.first?.lastValue != nil }

        let marker = OPCUAEvent(sourceNode: .server, eventType: "i=2041", message: "Before reconnect")
        store.eventLog.append([marker])
        store.togglePause()
        let frozen = try XCTUnwrap(store.currentItems.first?.lastValue?.value.description)

        // Watch the published states the views would see during the gap.
        let flag = Flag()
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                if store.isRestoring, store.currentItems.isEmpty { flag.isSet = true }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        try await service.reconnectPreservingSubscriptions()
        try await waitUntil { !store.isRestoring && !store.items.isEmpty }
        watcher.cancel()

        XCTAssertFalse(flag.isSet, "The paused view must not flash empty during the reconnect")
        XCTAssertTrue(store.isPaused)
        let restored = try XCTUnwrap(service.subscriptions.first?.monitoredItems.first)
        XCTAssertEqual(store.pausedSnapshot?.map(\.id), [restored.id], "Snapshot follows the new ids")
        XCTAssertEqual(store.item(for: restored.id)?.lastValue?.value.description, frozen)
        XCTAssertTrue(store.eventLog.contains(marker.id), "The event log survives a manual reconnect")

        // CurrentTime keeps changing: the live value moves on, the frozen one doesn't.
        try await waitUntil { store.liveItem(for: restored.id)?.lastValue?.value.description != frozen }
        XCTAssertEqual(store.item(for: restored.id)?.lastValue?.value.description, frozen)
    }

    /// The same node in two subscriptions has two trends; moving an item
    /// to another subscription takes its trend along.
    func test_trendsPerItem_andMoveKeepsTheTrend() async throws {
        let store = MonitorSessionStore(refreshInterval: .zero)
        store.attach(to: service)
        // Server_ServiceLevel: a number (CurrentTime is a DateTime, not charted);
        // every new item gets its initial value.
        let serviceLevel = OPCUANodeId(numericId: 2267)
        let first = try await service.createSubscription(publishingInterval: 100)
        let second = try await service.createSubscription(publishingInterval: 200)
        let fast = try await service.createMonitoredItem(nodeId: serviceLevel, displayName: "ServiceLevel",
                                                         subscriptionId: first, samplingInterval: 100, queueSize: 1)
        let slow = try await service.createMonitoredItem(nodeId: serviceLevel, displayName: "ServiceLevel",
                                                         subscriptionId: second, samplingInterval: 200, queueSize: 1)
        try await waitUntil { store.trend(forItem: fast.id)?.count == 1 && store.trend(forItem: slow.id)?.count == 1 }

        // A third subscription without that node: the item moves there with its samples.
        let third = try await service.createSubscription(publishingInterval: 100)
        let before = store.trend(forItem: fast.id)?.count ?? 0
        let results = try await service.moveMonitoredItems([fast.id], to: third)
        let moved = try XCTUnwrap(try? results.first?.get())
        try await waitUntil { store.liveItem(for: moved.id) != nil && store.liveItem(for: fast.id) == nil }
        XCTAssertGreaterThanOrEqual(store.trend(forItem: moved.id)?.count ?? 0, before)
        XCTAssertNil(store.trend(forItem: fast.id))
        XCTAssertNotNil(store.trend(forItem: slow.id), "The other subscription's trend is untouched")
    }

    @MainActor private final class Flag {
        var isSet = false
    }

    private func waitUntil(timeout: Duration = .seconds(30), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Condition not met in time") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// A port the kernel just handed out (bound to 0, then released).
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
