//
//  SimulationServerLifecycleTests.swift
//  OPC_playerTests
//
//  The simulation server service over its lifecycle, each test with its own
//  service instance (never `SimulationServerService.shared`), isolated
//  settings and a free random port: a NodeSet in file order child-before-
//  parent and instance-before-type, restart under a connected client, a port
//  change that keeps the model, live simulated values, and PubSub toggles
//  that survive a model reload.
//  Author: Lucas Abdulwahed
//

import Testing
import Foundation
@testable import OPC_player

@MainActor
@Suite("Simulation server lifecycle", .serialized)
final class SimulationServerLifecycleTests {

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

    private func makeService() -> SimulationServerService {
        let service = SimulationServerService(defaults: TestDefaults.make("SimLifecycle"), persistsSecrets: false)
        service.port = TestEnvironment.freePort()
        services.append(service)
        return service
    }

    /// Starts `service`; a port taken by a parallel test process is retried.
    private func start(_ service: SimulationServerService) async {
        for _ in 0..<5 {
            await service.start()
            guard case .portInUse = service.startFailure else { return }
            service.port = TestEnvironment.freePort()
        }
    }

    private func connect(_ service: SimulationServerService) async throws -> OPCUAService {
        let client = TestEnvironment.service()
        clients.append(client)
        try await client.connect(to: service.endpointURL, configuration: TestEnvironment.plainConfiguration)
        return client
    }

    private func node(_ id: String, _ browseName: String, _ cls: EditableNodeClass, parent: String = "",
                      references: [EditableReference] = []) -> EditableNode {
        let node = EditableNode(nodeId: id, browseName: browseName,
                                displayName: SimModelPlanner.localName(browseName), nodeClass: cls)
        node.parentNodeId = parent
        node.references = references
        return node
    }

    /// Child before parent, object before its parent object, instance
    /// before its own ObjectType: the file order a hand-edited NodeSet has.
    private func unsortedModel() -> EditableNodeSet {
        let set = EditableNodeSet(name: "Unsorted", namespaceUri: "http://example.com/iopcplayer/test/unsorted/")
        let level = node("ns=1;i=12", "1:Level", .variable, parent: "ns=1;i=11", references: [
            EditableReference(referenceType: "HasComponent", isForward: false, targetNodeId: "ns=1;i=11")
        ])
        level.dataType = "Double"
        level.value = "42.5"
        set.addNode(level)
        set.addNode(node("ns=1;i=11", "1:Tank", .object, parent: "ns=1;i=10", references: [
            EditableReference(referenceType: "HasComponent", isForward: false, targetNodeId: "ns=1;i=10"),
            EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=58")
        ]))
        set.addNode(node("ns=1;i=10", "1:Plant", .object, references: [
            EditableReference(referenceType: "Organizes", isForward: false, targetNodeId: "i=85"),
            EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "ns=1;i=50")
        ]))
        set.addNode(node("ns=1;i=50", "1:PlantType", .objectType, references: [
            EditableReference(referenceType: "HasSubtype", isForward: false, targetNodeId: "i=58")
        ]))
        return set
    }

    // Tests

    @Test(.timeLimit(.minutes(1)))
    func unsortedNodeSet_loadsCompletelyAndIsBrowsable() async throws {
        try await withCleanup {
            let service = makeService()
            service.simulateValues = false
            let loaded = await service.load(unsortedModel(), source: .editor, name: "Unsorted")
            #expect(loaded)
            await start(service)
            #expect(service.isRunning, "\(service.lastError ?? "")")
            #expect(service.failedNodeCount == 0, "\(service.loadFailures.map(\.line))")
            #expect(service.failedReferenceCount == 0, "\(service.loadFailures.map(\.line))")
            #expect(service.loadedNodeCount == 4)

            let client = try await connect(service)
            let plant = try await client.browseChildren(of: OPCUANodeId(namespaceIndex: 1, numericId: 10))
            #expect(plant.contains { $0.nodeId == OPCUANodeId(namespaceIndex: 1, numericId: 11) }, "Tank below Plant")
            let tank = try await client.browseChildren(of: OPCUANodeId(namespaceIndex: 1, numericId: 11))
            #expect(tank.contains { $0.nodeId == OPCUANodeId(namespaceIndex: 1, numericId: 12) }, "Level below Tank")
            let level = try await client.readValue(of: OPCUANodeId(namespaceIndex: 1, numericId: 12))
            #expect(level.value.value as? Double == 42.5)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func restartOnTheSamePort_connectedClientComesBack() async throws {
        try await withCleanup {
            let service = makeService()
            service.simulateValues = false
            await service.load(.demo(), source: .demo, name: "Demo")
            await start(service)
            #expect(service.isRunning, "\(service.lastError ?? "")")
            let port = service.port
            let client = try await connect(service)

            await service.stop()
            #expect(!service.isRunning)
            try await TestWait.until("the client to notice the outage") { !client.isConnected || client.isReconnecting }
            await service.start()
            #expect(service.isRunning, "\(service.lastError ?? "")")
            #expect(service.port == port)

            try await TestWait.until("the automatic reconnect", timeout: .seconds(30)) {
                client.isConnected && !client.isReconnecting
            }
            let label = try await client.readValue(of: OPCUANodeId(namespaceIndex: 1, numericId: 1005))
            #expect(label.value.value as? String == "iOPCPlayer Demo", "The model is still served")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func portChange_rebuildsOnTheNewPortAndKeepsTheModel() async throws {
        try await withCleanup {
            let service = makeService()
            service.simulateValues = false
            await service.load(.demo(), source: .demo, name: "Demo")
            await start(service)
            #expect(service.isRunning, "\(service.lastError ?? "")")
            let oldPort = service.port
            let nodes = service.loadedNodeCount
            await service.stop()

            var newPort = TestEnvironment.freePort()
            while newPort == oldPort { newPort = TestEnvironment.freePort() }
            service.port = newPort
            await start(service)
            #expect(service.isRunning, "\(service.lastError ?? "")")
            #expect(service.endpointURL.hasSuffix(":\(service.port)"))
            #expect(service.loadedNodeCount == nodes, "The loaded model moves along")
            #expect(!OPCUASimulationServer.isPort(inUse: UInt16(oldPort)), "The old port is released")

            let client = try await connect(service)
            let label = try await client.readValue(of: OPCUANodeId(namespaceIndex: 1, numericId: 1005))
            #expect(label.value.value as? String == "iOPCPlayer Demo")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func simulatedVariable_deliversLiveChanges() async throws {
        try await withCleanup {
            let service = makeService()
            service.simulationInterval = 200
            service.simulateValues = true
            await service.load(.demo(), source: .demo, name: "Demo")
            await start(service)
            #expect(service.isRunning, "\(service.lastError ?? "")")
            let client = try await connect(service)

            let counter = OPCUANodeId(namespaceIndex: 1, numericId: 1001)
            let subscription = try await client.createSubscription(publishingInterval: 100)
            _ = try await client.createMonitoredItem(nodeId: counter, displayName: "Counter", subscriptionId: subscription,
                                                     samplingInterval: 50, queueSize: 10)
            var values = Set<String>()
            try await TestWait.until("two different counter values", timeout: .seconds(10)) {
                for change in client.latestDataChanges where change.nodeId == counter {
                    values.insert(change.value.value.typedValue.description)
                }
                return values.count >= 2
            }
            #expect(values.count >= 2)
        }
    }

    @Test(.timeLimit(.minutes(1)),
          .enabled(if: TestEnvironment.multicastAvailable, "This Mac has no network interface that can send UDP multicast."))
    func pubSubToggles_areAppliedAgainAfterAReload() async throws {
        try await withCleanup {
            let service = makeService()
            service.simulationInterval = 100
            let udpPort = Int.random(in: 20_000...30_000)
            service.pubMulticastUrl = "opc.udp://224.0.0.22:\(udpPort)/"
            service.pubInterval = 100
            await service.load(.demo(), source: .demo, name: "Demo")
            await start(service)
            #expect(service.isRunning, "\(service.lastError ?? "")")
            service.publishViaPubSub = true
            let poll = Task { await service.pollDiagnostics() }
            defer { poll.cancel() }

            do {
                try await TestWait.until("the publisher", timeout: .seconds(6)) { service.isPublishing }
            } catch {
                // The probe passed, but the transport still refused its
                // multicast socket: shown as cancelled, never as passed. Any
                // other reason the publisher stopped is a failure.
                if service.serverLog.contains(where: { $0.contains(TestEnvironment.multicastRefusedLog) }) {
                    try Test.cancel("The PubSub transport could not open a multicast socket on this Mac.")
                }
                throw error
            }

            // A reload tears PubSub down with the old model; the wanted toggle
            // must be applied to the new one.
            let reloaded = await service.load(.demo(), source: .demo, name: "Demo")
            #expect(reloaded)
            try await TestWait.until("the reload to settle", timeout: .seconds(10)) { !service.isBusy && !service.isLoading }
            try await TestWait.until("the publisher after the reload", timeout: .seconds(6)) { service.isPublishing }
            #expect(service.publishViaPubSub, "The wanted state is kept")
            service.publishViaPubSub = false
            try await TestWait.until("the publisher to stop", timeout: .seconds(6)) { !service.isPublishing }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func secondInstance_onABusyPort_failsWithoutPretendingToRun() async throws {
        try await withCleanup {
            let first = makeService()
            first.simulateValues = false
            await start(first)
            #expect(first.isRunning, "\(first.lastError ?? "")")

            let second = makeService()
            second.port = first.port
            await second.start()
            #expect(!second.isRunning)
            #expect(second.startFailure == .portInUse(first.port))
            #expect(first.isRunning, "The first instance keeps serving")
            _ = try await connect(first)
        }
    }
}
