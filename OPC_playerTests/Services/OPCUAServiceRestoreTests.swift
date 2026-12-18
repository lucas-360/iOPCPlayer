//
//  OPCUAServiceRestoreTests.swift
//  OPC_playerTests
//
//  Restores against the in-process simulation server: values that arrive
//  before a restore is committed land in their own row, a large restore
//  keeps the main thread free, intervals from files are kept in range, and a
//  failed manual reconnect of a reverse connection listens again.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class OPCUAServiceRestoreTests: XCTestCase {

    private var server: OPCUASimulationServer!
    private var service: OPCUAService!
    private var port: UInt16 = 0

    private static let serverState = OPCUANodeId(numericId: 2259)
    private static let productName = OPCUANodeId(numericId: 2261)
    private static let serviceLevel = OPCUANodeId(numericId: 2267)
    private static let currentTime = OPCUANodeId(numericId: 2258)

    override func setUp() async throws {
        try await super.setUp()
        server = OPCUASimulationServer()
        port = UInt16(TestEnvironment.freePort())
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

    // Values before the commit

    /// A fast subscription restored first delivers its initial values while a
    /// large second one is still being created. Those values must show in
    /// their own rows (never under another item's previous id) and replace
    /// the values from before the outage.
    func test_newSession_initialValuesBeforeCommitLandInTheirOwnRows() async throws {
        let fast = try await service.createSubscription(publishingInterval: 50)
        // Removed again, so the remaining items' ids on the new server shift.
        let gap = try await service.createMonitoredItem(nodeId: Self.serviceLevel, displayName: "ServiceLevel",
                                                        subscriptionId: fast, samplingInterval: 0, queueSize: 1)
        _ = try await service.createMonitoredItem(nodeId: Self.serverState, displayName: "State",
                                                  subscriptionId: fast, samplingInterval: 0, queueSize: 1)
        _ = try await service.createMonitoredItem(nodeId: Self.productName, displayName: "ProductName",
                                                  subscriptionId: fast, samplingInterval: 0, queueSize: 1)
        try await service.deleteMonitoredItems([gap.id])
        try await addLargeSubscription(items: 3000)
        try await waitUntil { self.row(Self.serverState)?.lastValue != nil && self.row(Self.productName)?.lastValue != nil }

        let generation = service.sessionGeneration
        server.stop()
        try await waitUntil { self.service.isReconnecting }
        let restart = Date()
        server = OPCUASimulationServer()
        try server.start(onPort: port)
        try await waitUntil { self.service.sessionGeneration > generation && !self.service.isRestoringSubscriptions }

        try await waitUntil {
            (self.row(Self.serverState)?.lastUpdateTime ?? .distantPast) > restart
                && (self.row(Self.productName)?.lastUpdateTime ?? .distantPast) > restart
        }
        let state = try XCTUnwrap(row(Self.serverState)?.lastValue?.value.typedValue)
        let product = try XCTUnwrap(row(Self.productName)?.lastValue?.value.typedValue)
        if case .string = state { XCTFail("The State row shows another item's text: \(state)") }
        if case .int32 = state {} else { XCTFail("State is an Int32 enumeration, got \(state)") }
        if case .string = product {} else { XCTFail("ProductName is a string, got \(product)") }
    }

    /// A manual reconnect empties the rows until the commit: values that
    /// arrive before it are shown after it, not dropped.
    func test_manualReconnect_initialValuesBeforeCommitAreKept() async throws {
        let fast = try await service.createSubscription(publishingInterval: 50)
        _ = try await service.createMonitoredItem(nodeId: Self.productName, displayName: "ProductName",
                                                  subscriptionId: fast, samplingInterval: 0, queueSize: 1)
        try await addLargeSubscription(items: 3000)
        try await waitUntil { self.row(Self.productName)?.lastValue != nil }

        let start = Date()
        try await service.reconnectPreservingSubscriptions()
        XCTAssertFalse(service.isRestoringSubscriptions)
        // A static value is sent once per item: it must be there right away
        // or follow within a publishing interval, never stay empty.
        try await waitUntil(timeout: .seconds(5)) {
            (self.row(Self.productName)?.lastUpdateTime ?? .distantPast) > start
        }
        if case .string = row(Self.productName)?.lastValue?.value.typedValue {} else {
            XCTFail("ProductName expected, got \(String(describing: row(Self.productName)?.lastValue))")
        }
    }

    // Large restores

    func test_largeRestore_keepsTheMainThreadResponsive() async throws {
        let count = 10_000
        try await addLargeSubscription(items: count)
        let ticker = MainActorTicker()
        ticker.start()
        try await service.reconnectPreservingSubscriptions()
        let gap = ticker.stop()
        XCTAssertEqual(service.subscriptions.first?.monitoredItems.count, count)
        XCTAssertTrue(service.pendingRestore.isEmpty)
        XCTAssertLessThan(gap, 2.0, "Re-creating \(count) items blocked the main thread for \(gap) s")
    }

    // Intervals from files

    func test_hugeOrNonFinitePublishingInterval_isClampedAndNeverTraps() async throws {
        let huge = try await service.createSubscription(publishingInterval: 1e19)
        XCTAssertEqual(service.plan.first { $0.liveId == huge }?.publishingInterval,
                       OPCUAService.publishingIntervalRange.upperBound)
        let infinite = try await service.createSubscription(publishingInterval: .infinity)
        let fallback = try XCTUnwrap(service.plan.first { $0.liveId == infinite }?.publishingInterval)
        XCTAssertTrue(fallback.isFinite)

        // Losing it lists it as waiting with its interval in the name.
        service.markSubscriptionLost(huge, reason: "test")
        XCTAssertTrue(service.pendingRestore.contains { $0.kind == .subscription })
        try await waitUntil { self.service.pendingRestore.isEmpty && !self.service.isRestoringSubscriptions }
    }

    func test_wholeMilliseconds_neverTraps() {
        XCTAssertEqual(OPCUAService.wholeMilliseconds(250.7), 250)
        XCTAssertEqual(OPCUAService.wholeMilliseconds(.infinity), 0)
        XCTAssertEqual(OPCUAService.wholeMilliseconds(.nan), 0)
        XCTAssertEqual(OPCUAService.wholeMilliseconds(1e19), 1_000_000_000_000_000)
        XCTAssertEqual(OPCUAService.wholeMilliseconds(-1e19), -1_000_000_000_000_000)
    }

    func test_samplingIntervalOfARequest_isClamped() async throws {
        let subscription = try await service.createSubscription(publishingInterval: 250)
        let results = try await service.createMonitoredItems(
            [MonitoredItemRequest(nodeId: Self.currentTime, displayName: "Huge", samplingInterval: 1e19),
             MonitoredItemRequest(nodeId: Self.currentTime, displayName: "Negative", samplingInterval: -5)],
            subscriptionId: subscription)
        XCTAssertEqual(results.count, 2)
        let items = try XCTUnwrap(service.plan.first { $0.liveId == subscription }?.items)
        XCTAssertEqual(items.map(\.samplingInterval), [OPCUAService.samplingIntervalRange.upperBound, -1])
    }

    // Reverse connect

    /// After a failed manual reconnect of a reverse connection the next
    /// Reconnect listens again (the server's URL is usually unreachable);
    /// a forward connect ends that.
    func test_failedReverseReconnect_resumesListening() async throws {
        let simulation = SimulationServerService(defaults: TestDefaults.make("RestoreReverse"), persistsSecrets: false)
        simulation.port = TestEnvironment.freePort()
        simulation.simulateValues = false
        await simulation.start()
        XCTAssertTrue(simulation.isRunning, simulation.lastError ?? "")
        let client = TestEnvironment.service()
        client.persistToDatabase = false
        addTeardownBlock { @MainActor in
            client.cancelReverseConnect()
            await client.disconnect()
            await simulation.stop()
        }
        XCTAssertFalse(client.resumesReverseConnect)

        let listenPort = UInt16(TestEnvironment.freePort())
        let parameters = OPCUAService.ReverseConnectParameters(port: listenPort, listenHosts: ["127.0.0.1"],
                                                                timeout: .seconds(2))
        let connecting = Task { try await client.connectReverse(parameters,
                                                                configuration: TestEnvironment.plainConfiguration) }
        try await Task.sleep(for: .milliseconds(400))
        _ = await simulation.addReverseConnect(url: "opc.tcp://127.0.0.1:\(listenPort)")
        try await connecting.value
        XCTAssertTrue(client.isConnected)
        XCTAssertFalse(client.resumesReverseConnect, "Connected: nothing to resume")

        await simulation.stop()
        do {
            try await client.reconnectPreservingSubscriptions()
            XCTFail("No server dials in")
        } catch {}
        XCTAssertFalse(client.isConnected)
        XCTAssertTrue(client.resumesReverseConnect, "Reconnect must listen again")

        do {
            try await client.connect(to: "opc.tcp://127.0.0.1:\(TestEnvironment.freePort())",
                                     configuration: TestEnvironment.plainConfiguration)
        } catch {}
        XCTAssertFalse(client.resumesReverseConnect, "A forward connect replaces the kept reverse setup")
    }

    /// The same through the view model the menus and the status bar use:
    /// after the failed reconnect it offers Reconnect, and Reconnect waits
    /// for the server to dial in instead of dialing the server URL.
    func test_failedReverseReconnect_viewModelReconnectListensAgain() async throws {
        let first = SimulationServerService(defaults: TestDefaults.make("RestoreReverseVM1"), persistsSecrets: false)
        first.port = TestEnvironment.freePort()
        first.simulateValues = false
        await first.start()
        XCTAssertTrue(first.isRunning, first.lastError ?? "")
        let second = SimulationServerService(defaults: TestDefaults.make("RestoreReverseVM2"), persistsSecrets: false)
        second.port = TestEnvironment.freePort()
        second.simulateValues = false
        let viewModel = TestEnvironment.mainViewModel()
        // A forward dial would fail here: nothing listens on this port.
        viewModel.serverUrl = "opc.tcp://127.0.0.1:\(TestEnvironment.freePort())"
        let client = viewModel.opcuaService
        client.persistToDatabase = false
        addTeardownBlock { @MainActor in
            client.cancelReverseConnect()
            await client.disconnect()
            await first.stop()
            await second.stop()
        }

        let listenPort = UInt16(TestEnvironment.freePort())
        // Generous: under a loaded parallel test run the server may dial in late.
        let parameters = OPCUAService.ReverseConnectParameters(port: listenPort, listenHosts: ["127.0.0.1"],
                                                                timeout: .seconds(6))
        let connecting = Task { try await client.connectReverse(parameters,
                                                                configuration: TestEnvironment.plainConfiguration) }
        try await Task.sleep(for: .milliseconds(400))
        _ = await first.addReverseConnect(url: "opc.tcp://127.0.0.1:\(listenPort)")
        try await connecting.value
        // The view model mirrors the service on the main queue: wait for it.
        try await waitUntil(timeout: .seconds(10)) { viewModel.isConnected }
        XCTAssertFalse(viewModel.resumesReverseConnect)

        // The manual reconnect closes the session and listens again; the
        // server is stopped before it dials back (its redial interval is 2 s),
        // so this is a failed manual reconnect and not a detected loss.
        let manual = Task { await viewModel.reconnect() }
        await first.stop()
        await manual.value
        try await waitUntil(timeout: .seconds(10)) { viewModel.resumesReverseConnect && !viewModel.isReconnecting }
        XCTAssertFalse(viewModel.isConnected, "No server dials in")
        XCTAssertFalse(viewModel.isReconnecting)
        XCTAssertFalse(viewModel.isReconnectStopped)
        XCTAssertTrue(viewModel.resumesReverseConnect, "Reconnect must stay available")

        await second.start()
        XCTAssertTrue(second.isRunning, second.lastError ?? "")
        let reconnecting = Task { await viewModel.reconnect() }
        try await Task.sleep(for: .milliseconds(400))
        _ = await second.addReverseConnect(url: "opc.tcp://127.0.0.1:\(listenPort)")
        await reconnecting.value
        try await waitUntil(timeout: .seconds(10)) { viewModel.isConnected }
        XCTAssertTrue(viewModel.isConnected, "Reconnect listened again and the server dialed in")
        XCTAssertFalse(viewModel.resumesReverseConnect)
    }

    // Helpers

    private func row(_ nodeId: OPCUANodeId) -> OPCUAMonitoredItem? {
        service.subscriptions.lazy.flatMap(\.monitoredItems).first { $0.nodeId == nodeId }
    }

    /// A second subscription with many items: its restore outlasts the
    /// publishing interval of the first one.
    private func addLargeSubscription(items count: Int) async throws {
        let subscription = try await service.createSubscription(publishingInterval: 1000)
        let requests = (0..<count).map {
            MonitoredItemRequest(nodeId: Self.currentTime, displayName: "CurrentTime \($0)",
                                 samplingInterval: 1000, queueSize: 1)
        }
        let results = try await service.createMonitoredItems(requests, subscriptionId: subscription)
        XCTAssertEqual(results.filter { (try? $0.get()) != nil }.count, count)
    }

    private func waitUntil(timeout: Duration = .seconds(30), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Condition not met in time") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// Longest stretch the main actor did not get to run a 10 ms timer.
@MainActor
final class MainActorTicker {
    private var task: Task<Void, Never>?
    private var last = ContinuousClock.now
    private var maxGap: Duration = .zero

    func start() {
        last = .now
        task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
                guard let self else { return }
                let now = ContinuousClock.now
                self.maxGap = max(self.maxGap, now - self.last)
                self.last = now
            }
        }
    }

    /// Seconds.
    func stop() -> Double {
        task?.cancel()
        task = nil
        let now = ContinuousClock.now
        maxGap = max(maxGap, now - last)
        return Double(maxGap.components.seconds) + Double(maxGap.components.attoseconds) / 1e18
    }
}
