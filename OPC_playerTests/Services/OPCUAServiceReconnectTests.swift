//
//  OPCUAServiceReconnectTests.swift
//  OPC_playerTests
//
//  OPCUAService against the in-process simulation server on a free port:
//  the typed session events drive the reconnect state. A resumed session
//  keeps its subscriptions, a new session gets them re-created.
//  Author: Lucas Abdulwahed
//

import Darwin
import XCTest
@testable import OPC_player

@MainActor
final class OPCUAServiceReconnectTests: XCTestCase {

    private var server: OPCUASimulationServer!
    private var service: OPCUAService!
    private var port: UInt16 = 0

    override func setUp() async throws {
        try await super.setUp()
        server = OPCUASimulationServer()
        port = try Self.freePort()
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

    func test_resumedSession_keepsSubscriptionsWithoutRestore() async throws {
        let subscriptionId = try await createMonitoredSubscription()
        let generation = service.sessionGeneration

        try await restartServer(replacing: false)
        try await waitUntil { self.service.isConnected && !self.service.isReconnecting }

        // Give a (wrong) restore the chance to run before checking it did not.
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(service.sessionGeneration, generation, "A resumed session must not be restored")
        XCTAssertEqual(service.subscriptions.map(\.id), [subscriptionId])
        XCTAssertNil(service.subscriptions.first?.lostReason)
        XCTAssertEqual(service.reconnectAttempts, 0)
    }

    func test_newSession_recreatesSubscriptionsAndItems() async throws {
        _ = try await createMonitoredSubscription()
        let generation = service.sessionGeneration

        try await restartServer(replacing: true)
        try await waitUntil { self.service.sessionGeneration > generation }

        XCTAssertTrue(service.isConnected)
        XCTAssertFalse(service.isReconnecting)
        XCTAssertFalse(service.isRestoringSubscriptions)
        XCTAssertEqual(service.subscriptions.count, 1)
        let restored = try XCTUnwrap(service.subscriptions.first)
        // A new server instance may hand out the same id again; what counts is
        // that the subscription exists on the new session and delivers.
        XCTAssertNil(restored.lostReason)
        XCTAssertEqual(restored.publishingInterval, 250, "Same requested parameters")
        XCTAssertEqual(restored.monitoredItems.map(\.nodeId), [OPCUANodeId(numericId: 2258)])
        let since = Date()
        try await waitUntil {
            self.service.latestDataChanges.contains { $0.nodeId == OPCUANodeId(numericId: 2258) && $0.timestamp > since }
        }
    }

    func test_newSession_restoresModeFilterAndEventMonitor() async throws {
        let subscriptionId = try await service.createSubscription(publishingInterval: 250)
        let outcomes = try await service.createMonitoredItems([
            MonitoredItemRequest(nodeId: OPCUANodeId(numericId: 2258), displayName: "CurrentTime",
                                 samplingInterval: 250, queueSize: 1),
            MonitoredItemRequest(nodeId: OPCUANodeId(numericId: 2259), displayName: "State",
                                 samplingInterval: 250, queueSize: 1, mode: .disabled),
            MonitoredItemRequest(nodeId: OPCUANodeId(numericId: 2267), displayName: "ServiceLevel",
                                 samplingInterval: 250, queueSize: 1),
            MonitoredItemRequest(nodeId: OPCUANodeId(namespaceIndex: 7, stringId: "does-not-exist"),
                                 displayName: "Missing", samplingInterval: 250, queueSize: 1),
        ], subscriptionId: subscriptionId)
        XCTAssertEqual(outcomes.count, 4, "Index-aligned results")
        let created = try outcomes.prefix(3).map { try $0.get() }
        XCTAssertThrowsError(try outcomes[3].get(), "A rejected item fails alone")
        XCTAssertEqual(created[1].monitoringMode, .disabled)

        // Live changes are mirrored into the model.
        try await service.setMonitoringMode(subscriptionId: subscriptionId, monitoredItemId: created[1].monitoredItemId,
                                            mode: .sampling)
        let deadband = OPCUADataChangeFilter(trigger: .statusValue, deadbandType: .absolute, deadbandValue: 0.5)
        try await service.modifyMonitoredItem(subscriptionId: subscriptionId, monitoredItemId: created[2].monitoredItemId,
                                              samplingInterval: 500, queueSize: 2, dataChangeFilter: deadband)
        var items = try XCTUnwrap(service.subscriptions.first).monitoredItems
        XCTAssertEqual(items.first { $0.nodeId == OPCUANodeId(numericId: 2259) }?.monitoringMode, .sampling)
        XCTAssertEqual(items.first { $0.nodeId == OPCUANodeId(numericId: 2267) }?.dataChangeFilter, deadband)

        let events = try await service.startEventMonitor(EventMonitorRequest(), in: subscriptionId)
        XCTAssertGreaterThan(events.revisedQueueSize ?? 0, 1, "Event bursts need more than one queue slot")
        let oldKeys = Dictionary(uniqueKeysWithValues: items.map { ($0.nodeId, $0.id) })
        let generation = service.sessionGeneration

        try await restartServer(replacing: true)
        try await waitUntil { self.service.sessionGeneration > generation }

        let restored = try XCTUnwrap(service.subscriptions.first)
        items = restored.monitoredItems
        XCTAssertEqual(service.subscriptions.count, 1)
        XCTAssertEqual(items.count, oldKeys.count, "Every item exactly once")
        XCTAssertEqual(Set(items.map(\.nodeId)), Set(oldKeys.keys))
        XCTAssertEqual(items.first { $0.nodeId == OPCUANodeId(numericId: 2259) }?.monitoringMode, .sampling)
        let level = try XCTUnwrap(items.first { $0.nodeId == OPCUANodeId(numericId: 2267) })
        XCTAssertEqual(level.dataChangeFilter, deadband)
        XCTAssertEqual(level.queueSize, 2)
        XCTAssertTrue(service.pendingRestore.isEmpty)

        // The event monitor came back once, in the restored subscription.
        let status = try XCTUnwrap(service.eventMonitorStatus(events.localId))
        XCTAssertEqual(status.key?.subscriptionId, restored.id)

        // Consumers can follow every old key to the new one.
        for item in items {
            let old = try XCTUnwrap(oldKeys[item.nodeId])
            XCTAssertEqual(service.monitoredItemRemap?.map(old) ?? old, item.id)
        }
    }

    func test_manualReconnect_keepsSubscriptions() async throws {
        let subscriptionId = try await createMonitoredSubscription()
        let events = try await service.startEventMonitor(EventMonitorRequest(), in: subscriptionId)
        let generation = service.sessionGeneration

        try await service.reconnectPreservingSubscriptions()

        XCTAssertTrue(service.isConnected)
        XCTAssertFalse(service.isRestoringSubscriptions)
        XCTAssertEqual(service.sessionGeneration, generation + 1)
        XCTAssertEqual(service.subscriptions.count, 1)
        XCTAssertEqual(service.subscriptions.first?.publishingInterval, 250)
        XCTAssertEqual(service.subscriptions.first?.monitoredItems.map(\.nodeId), [OPCUANodeId(numericId: 2258)])
        XCTAssertNotNil(service.eventMonitorStatus(events.localId)?.key)
    }

    func test_manualReconnectFailure_keepsPlanForNextConnect() async throws {
        let subscriptionId = try await createMonitoredSubscription()
        let events = try await service.startEventMonitor(EventMonitorRequest(), in: subscriptionId)
        service.defaultSubscriptionId = subscriptionId
        let url = "opc.tcp://localhost:\(port)"

        server.stop()
        try await waitUntil { self.service.isReconnecting }
        do {
            try await service.reconnectPreservingSubscriptions()
            XCTFail("No server to reconnect to")
        } catch {}
        XCTAssertFalse(service.isConnected)
        XCTAssertFalse(service.isRestoringSubscriptions)
        XCTAssertNotNil(service.eventMonitorStatus(events.localId), "The plan waits for the next connect")

        server = OPCUASimulationServer()
        try server.start(onPort: port)
        var config = OPCUAClientConfiguration()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        try await service.connect(to: url, configuration: config)

        XCTAssertEqual(service.subscriptions.count, 1)
        let restored = try XCTUnwrap(service.subscriptions.first)
        XCTAssertEqual(restored.monitoredItems.map(\.nodeId), [OPCUANodeId(numericId: 2258)])
        XCTAssertEqual(service.eventMonitorStatus(events.localId)?.key?.subscriptionId, restored.id)
        XCTAssertEqual(service.defaultSubscriptionId, restored.id, "The default follows its subscription")

        // An explicit disconnect drops a kept plan.
        server.stop()
        try await waitUntil { self.service.isReconnecting }
        do {
            try await service.reconnectPreservingSubscriptions()
            XCTFail("No server to reconnect to")
        } catch {}
        await service.disconnect()
        XCTAssertNil(service.eventMonitorStatus(events.localId))
    }

    func test_modifyMonitoredItem_keepsRevisedValuesAcrossLaterCommits() async throws {
        let subscriptionId = try await createMonitoredSubscription()
        let item = try XCTUnwrap(service.subscriptions.first?.monitoredItems.first)
        try await service.modifyMonitoredItem(subscriptionId: subscriptionId, monitoredItemId: item.monitoredItemId,
                                              samplingInterval: 500, queueSize: 2)
        XCTAssertEqual(service.subscriptions.first?.monitoredItems.first?.samplingInterval, 500)
        XCTAssertEqual(service.subscriptions.first?.monitoredItems.first?.queueSize, 2)

        // Another subscription's restore rebuilds every row from the plan.
        let other = try await service.createSubscription(publishingInterval: 1000)
        let revision = service.planRevision
        service.markSubscriptionLost(other, reason: "test")
        try await waitUntil {
            !self.service.isRestoringSubscriptions && self.service.planRevision > revision
                && self.service.subscriptions.allSatisfy { $0.lostReason == nil }
        }
        let row = try XCTUnwrap(service.subscriptions.first { $0.id == subscriptionId }?.monitoredItems.first)
        XCTAssertEqual(row.samplingInterval, 500, "The modified value, not the one of the creation")
        XCTAssertEqual(row.queueSize, 2)
    }

    func test_rejectedItem_staysPendingAndIsRetried() async throws {
        let probe = OPCNodeId(namespace: 1, stringId: "Test.Probe")
        try addVariable(probe)
        let subscriptionId = try await createMonitoredSubscription()
        _ = try await service.createMonitoredItem(nodeId: OPCUANodeId(from: probe), displayName: "Probe",
                                                  subscriptionId: subscriptionId, samplingInterval: 250, queueSize: 1)
        let generation = service.sessionGeneration

        // The new server instance does not have the node (yet).
        try await restartServer(replacing: true)
        try await waitUntil { self.service.sessionGeneration > generation }
        XCTAssertEqual(service.pendingRestore.map(\.displayName), ["Probe"], "Kept, not dropped")
        XCTAssertEqual(service.subscriptions.first?.monitoredItems.count, 1)

        try addVariable(probe)
        service.retryPendingRestore()
        try await waitUntil { self.service.pendingRestore.isEmpty && !self.service.isRestoringSubscriptions }
        let items = try XCTUnwrap(service.subscriptions.first).monitoredItems
        XCTAssertEqual(items.count, 2, "Each item once")
        XCTAssertEqual(Set(items.map(\.nodeId)), [OPCUANodeId(numericId: 2258), OPCUANodeId(from: probe)])
    }

    func test_subscriptionLostDuringRestore_createsNoDuplicates() async throws {
        let first = try await createMonitoredSubscription()
        let second = try await createMonitoredSubscription()
        let revision = service.planRevision

        service.markSubscriptionLost(first, reason: "test")
        XCTAssertTrue(service.isRestoringSubscriptions)
        // Asked for again while the pass runs: picked up, never run twice.
        service.retryPendingRestore()
        service.markSubscriptionLost(second, reason: "test")
        try await waitUntil {
            !self.service.isRestoringSubscriptions && self.service.planRevision > revision
                && self.service.pendingRestore.isEmpty
                && self.service.subscriptions.allSatisfy { $0.lostReason == nil }
        }
        // A last pass may still be due; let it settle.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(service.subscriptions.count, 2)
        for subscription in service.subscriptions {
            XCTAssertEqual(subscription.monitoredItems.map(\.nodeId), [OPCUANodeId(numericId: 2258)])
        }
        XCTAssertEqual(Set(service.subscriptions.map(\.id)).count, 2)
    }

    func test_disconnectDuringRestore_leavesNoState() async throws {
        let subscriptionId = try await createMonitoredSubscription()
        service.markSubscriptionLost(subscriptionId, reason: "test")
        XCTAssertTrue(service.isRestoringSubscriptions)

        await service.disconnect()
        XCTAssertFalse(service.isRestoringSubscriptions)
        XCTAssertTrue(service.subscriptions.isEmpty)
        XCTAssertTrue(service.pendingRestore.isEmpty)

        // No late commit from the cancelled pass.
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(service.subscriptions.isEmpty)
        XCTAssertTrue(service.pendingRestore.isEmpty)
        XCTAssertFalse(service.isRestoringSubscriptions)
    }

    func test_ensureSubscription_concurrentCallersShareOne() async throws {
        let service: OPCUAService = self.service
        async let first = service.ensureSubscription()
        async let second = service.ensureSubscription()
        let (a, b) = try await (first, second)
        XCTAssertEqual(a, b)
        XCTAssertEqual(service.subscriptions.count, 1)

        let other = try await service.createSubscription(publishingInterval: 1000)
        service.defaultSubscriptionId = other
        let target = try await service.ensureSubscription()
        XCTAssertEqual(target, other, "The default subscription is the target")
        let preferred = try await service.ensureSubscription(preferred: a)
        XCTAssertEqual(preferred, a)
    }

    func test_deleteEventMonitor_leavesPlan() async throws {
        let subscriptionId = try await createMonitoredSubscription()
        let events = try await service.startEventMonitor(EventMonitorRequest(), in: subscriptionId)
        try await service.stopEventMonitor(events.localId)
        XCTAssertNil(service.eventMonitorStatus(events.localId))
    }

    // Helpers

    private func createMonitoredSubscription() async throws -> UInt32 {
        let id = try await service.createSubscription(publishingInterval: 250)
        _ = try await service.createMonitoredItem(nodeId: OPCUANodeId(numericId: 2258), displayName: "CurrentTime",
                                                  subscriptionId: id, samplingInterval: 250, queueSize: 1)
        return id
    }

    private func addVariable(_ nodeId: OPCNodeId) throws {
        let descriptor = OPCServerNodeDescriptor()
        descriptor.nodeId = nodeId
        descriptor.browseName = nodeId.identifier as? String ?? "Variable"
        descriptor.displayName = descriptor.browseName
        descriptor.nodeClass = .variable
        descriptor.parentNodeId = OPCNodeId.objectsFolder()
        descriptor.referenceToParent = OPCNodeId(namespace: 0, numericId: 35)
        descriptor.typeDefinition = OPCNodeId(namespace: 0, numericId: 63)
        descriptor.dataType = OPCNodeId(namespace: 0, numericId: 6)
        descriptor.valueRank = -1
        descriptor.accessLevel = 3
        try server.addNode(descriptor)
    }

    /// Drops the connection; `replacing` starts a new server instance (no
    /// sessions), otherwise the same one resumes the session.
    private func restartServer(replacing: Bool) async throws {
        server.stop()
        try await waitUntil { self.service.isReconnecting }
        XCTAssertFalse(service.isConnected)
        XCTAssertGreaterThanOrEqual(service.reconnectAttempts, 1)
        if replacing {
            server = OPCUASimulationServer()
        }
        try server.start(onPort: port)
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
