//
//  ClientServerIntegrationTests.swift
//  OPC_playerTests
//
//  The app's client (OPCUAService over the C++ wrapper) against the
//  in-process simulation server on a free port: error paths surface as the
//  matching OPCUAError instead of crashes or empty results, timestamps keep
//  their sub-second part through the Swift model, the history read honours
//  its limit and reports more data, and a new session after a server restart
//  delivers each value change exactly once. Bridge-level cases (double free
//  of rejected items, browse paging, session resume) are in
//  OPCUAClientCoreTests, OPCUABridgeTests and OPCUAServiceReconnectTests.
//  Author: Lucas Abdulwahed
//

import Testing
import Foundation
@testable import OPC_player

@MainActor
@Suite("Client against the simulation server", .serialized)
final class ClientServerIntegrationTests {

    private var services: [SimulationServerService] = []
    private var clients: [OPCUAService] = []

    /// Runs a test body and tears everything down before the next test of
    /// the serialized suite starts, also when the body throws: clients
    /// first, so no reconnect attempt runs into the next test, then the
    /// servers.
    private func withCleanup(_ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch {
            await finish()
            throw error
        }
        await finish()
    }

    private func finish() async {
        for client in clients { await client.disconnect() }
        for service in services { await service.stop() }
        clients = []
        services = []
    }

    // Helpers

    private static let label = OPCUANodeId(namespaceIndex: 1, numericId: 1005)
    private static let temperature = OPCUANodeId(namespaceIndex: 1, numericId: 1003)

    /// The demo model on a free port; `simulate` drives the values.
    private func startDemo(port: Int? = nil, simulate: Bool = false, interval: Double = 1000) async throws
        -> SimulationServerService {
        let service = SimulationServerService(defaults: TestDefaults.make("ClientServer"), persistsSecrets: false)
        services.append(service)
        service.simulateValues = simulate
        service.simulationInterval = interval
        service.port = port ?? TestEnvironment.freePort()
        await service.load(.demo(), source: .demo, name: "Demo")
        for _ in 0..<5 {
            await service.start()
            guard port == nil, case .portInUse = service.startFailure else { break }
            service.port = TestEnvironment.freePort()
        }
        try #require(service.isRunning, "\(service.lastError ?? "")")
        return service
    }

    private func connect(_ service: SimulationServerService) async throws -> OPCUAService {
        let client = TestEnvironment.service()
        clients.append(client)
        try await client.connect(to: service.endpointURL, configuration: TestEnvironment.plainConfiguration)
        return client
    }

    // Error paths

    @Test(.timeLimit(.minutes(1)))
    func unknownNode_isRefusedAsMonitoringFailure_andAddsNoItem() async throws {
        try await withCleanup {
            let client = try await connect(try await startDemo())
            let subscription = try await client.createSubscription(publishingInterval: 250)
            let unknown = OPCUANodeId(numericId: 999_999)

            await #expect {
                _ = try await client.createMonitoredItem(nodeId: unknown, displayName: "Missing", subscriptionId: subscription)
            } throws: { error in
                guard case OPCUAError.monitoringFailed = error else { return false }
                return true
            }
            #expect(client.subscriptions.first { $0.id == subscription }?.monitoredItems.isEmpty == true)

            // In a batch only the bad node fails, index-aligned.
            let outcomes = try await client.createMonitoredItems([
                MonitoredItemRequest(nodeId: unknown, displayName: "Missing", samplingInterval: 250, queueSize: 1),
                MonitoredItemRequest(nodeId: Self.label, displayName: "Label", samplingInterval: 250, queueSize: 1),
                MonitoredItemRequest(nodeId: .server, displayName: "Server object", samplingInterval: 250, queueSize: 1)
            ], subscriptionId: subscription)
            #expect(outcomes.count == 3)
            #expect((try? outcomes[0].get()) == nil)
            #expect((try? outcomes[1].get())?.nodeId == Self.label)
            #expect((try? outcomes[2].get()) == nil, "An object has no Value attribute to monitor")
            #expect(client.subscriptions.first { $0.id == subscription }?.monitoredItems.map(\.nodeId) == [Self.label])

            // The session is unharmed.
            let value = try await client.readValue(of: Self.label)
            #expect(value.status.isGood)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func browseAndReadOfUnknownNodes_failWithTheirOwnError() async throws {
        try await withCleanup {
            let client = try await connect(try await startDemo())
            let unknown = OPCUANodeId(namespaceIndex: 1, numericId: 999_999)
            await #expect {
                _ = try await client.browseChildren(of: unknown)
            } throws: { error in
                guard case OPCUAError.browseFailed = error else { return false }
                return true
            }
            await #expect {
                _ = try await client.readNodeInfo(of: unknown)
            } throws: { error in
                guard case OPCUAError.readFailed = error else { return false }
                return true
            }
            // A value read of an unknown node is a Bad data value, not an empty Good one.
            if let value = try? await client.readValue(of: unknown) {
                #expect(value.status.isBad)
            }
        }
    }

    // Timestamps

    @Test(.timeLimit(.minutes(1)))
    func timestamps_keepTheirSubSecondPart() async throws {
        try await withCleanup {
            let client = try await connect(try await startDemo())
            var sawFraction = false
            for _ in 0..<10 where !sawFraction {
                let value = try await client.readValue(of: OPCUANodeId(numericId: 2258))
                let stamps = [value.sourceTimestamp, value.serverTimestamp].compactMap { $0 }
                #expect(!stamps.isEmpty, "CurrentTime carries timestamps")
                sawFraction = stamps.contains { $0.timeIntervalSince1970.truncatingRemainder(dividingBy: 1) != 0 }
                try await Task.sleep(for: .milliseconds(37))
            }
            #expect(sawFraction, "Ten reads never all land on a whole second unless the fraction is cut off")
        }
    }

    // History

    @Test(.timeLimit(.minutes(1)))
    func historyRead_honoursTheLimitAndReportsMoreData() async throws {
        try await withCleanup {
            let client = try await connect(try await startDemo(simulate: true, interval: 50))
            let start = Date().addingTimeInterval(-60)
            // The historizing Temperature records every simulation tick.
            var all: [OPCUADataValue] = []
            let deadline = ContinuousClock.now + .seconds(15)
            while all.count < 8 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(200))
                all = try await client.readHistoryRawResult(nodeId: Self.temperature, startTime: start,
                                                            endTime: Date().addingTimeInterval(5), maxValues: 10_000).values
            }
            try #require(all.count >= 8, "The server keeps the history of Temperature")

            let end = Date().addingTimeInterval(5)
            let limited = try await client.readHistoryRawResult(nodeId: Self.temperature, startTime: start, endTime: end,
                                                                maxValues: 3)
            #expect(limited.values.count == 3, "maxValues is the total limit")
            #expect(limited.moreDataAvailable, "Cut values are reported, not silently dropped")

            let complete = try await client.readHistoryRawResult(nodeId: Self.temperature, startTime: start, endTime: end,
                                                                 maxValues: 10_000)
            #expect(complete.values.count >= all.count)
            #expect(!complete.moreDataAvailable)
            let times = complete.values.compactMap { $0.sourceTimestamp ?? $0.serverTimestamp }
            #expect(zip(times, times.dropFirst()).allSatisfy { $0 <= $1 }, "Oldest first")
        }
    }

    // Reconnect

    @Test(.timeLimit(.minutes(2)))
    func newServerInstance_deliversEachChangeExactlyOnce() async throws {
        try await withCleanup {
            let first = try await startDemo()
            let port = first.port
            let client = try await connect(first)
            let subscription = try await client.createSubscription(publishingInterval: 100)
            _ = try await client.createMonitoredItem(nodeId: Self.label, displayName: "Label", subscriptionId: subscription,
                                                     samplingInterval: 50, queueSize: 10)
            let generation = client.sessionGeneration

            // The plant restarts: a new server instance (new sessions) on the same port.
            await first.stop()
            try await TestWait.until("the outage") { !client.isConnected || client.isReconnecting }
            _ = try await startDemo(port: port)
            try await TestWait.until("the restored session", timeout: .seconds(45)) {
                client.sessionGeneration > generation && client.isConnected && !client.isRestoringSubscriptions
            }
            #expect(client.subscriptions.count == 1, "No duplicate subscription")
            #expect(client.subscriptions.first?.monitoredItems.map(\.nodeId) == [Self.label], "No duplicate item")

            let marker = "once-\(UUID().uuidString.prefix(8))"
            try await client.writeValue(OPCUAVariant(value: marker, type: .string), to: Self.label)
            @MainActor func deliveries() -> Int {
                client.recentDataChanges.count { $0.nodeId == Self.label && $0.value.value.value as? String == marker }
            }
            try await TestWait.until("the written value", timeout: .seconds(10)) { deliveries() > 0 }
            // Time for a duplicate from a second (stale) subscription to show up.
            try await Task.sleep(for: .milliseconds(600))
            #expect(deliveries() == 1, "Each change arrives once per item")
        }
    }
}
