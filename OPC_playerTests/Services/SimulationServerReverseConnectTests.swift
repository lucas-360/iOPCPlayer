//
//  SimulationServerReverseConnectTests.swift
//  OPC_playerTests
//
//  Reverse connect targets of the simulation server service, each test with
//  its own service instance, isolated settings and a free random port: no
//  target while stopped or for a bad URL, a target that reaches a waiting
//  client, removing one, and the list emptied when the server stops or a
//  model load restarts it (the bridge handles die with the instance).
//  Author: Lucas Abdulwahed
//

import Testing
import Foundation
@testable import OPC_player

@MainActor
@Suite("Simulation server reverse connect", .serialized)
final class SimulationServerReverseConnectTests {

    private var services: [SimulationServerService] = []
    private var clients: [OPCUAService] = []

    /// Clients first, so no reverse wait or reconnect runs into the next
    /// test, then the servers; also when the body throws.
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
        for client in clients {
            client.cancelReverseConnect()
            await client.disconnect()
        }
        for service in services { await service.stop() }
        clients = []
        services = []
    }

    // Helpers

    private func makeService() -> SimulationServerService {
        let service = SimulationServerService(defaults: TestDefaults.make("SimReverse"), persistsSecrets: false)
        service.port = TestEnvironment.freePort()
        service.simulateValues = false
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

    /// A loopback URL nobody listens on: the server keeps redialing it.
    private func idleClientURL() -> String {
        "opc.tcp://127.0.0.1:\(TestEnvironment.freePort())"
    }

    // Tests

    @Test(.timeLimit(.minutes(1)))
    func add_whileStopped_listsNothing() async throws {
        try await withCleanup {
            let service = makeService()
            let target = await service.addReverseConnect(url: idleClientURL())
            #expect(target == nil)
            #expect(service.reverseConnectTargets.isEmpty)
            #expect(service.reverseConnectError != nil)

            await start(service)
            #expect(service.isRunning, "\(service.lastError ?? "")")
            #expect(service.reverseConnectError == nil, "Starting clears the stale error")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func add_rejectsURLsTheServerCannotDial() async throws {
        try await withCleanup {
            let service = makeService()
            await start(service)
            #expect(service.isRunning, "\(service.lastError ?? "")")
            for url in ["", "   ", "opc.tcp://localhost", "http://localhost:4844", "not a url"] {
                #expect(SimulationServerService.reverseConnectProblem(in: url) != nil, "\(url)")
                let target = await service.addReverseConnect(url: url)
                #expect(target == nil, "\(url)")
                #expect(service.reverseConnectError != nil, "\(url)")
            }
            #expect(service.reverseConnectTargets.isEmpty)
            #expect(SimulationServerService.reverseConnectProblem(in: SimulationServerService.defaultReverseConnectURL) == nil)
            #expect(SimulationServerService.reverseConnectProblem(in: " opc.tcp://[::1]:4844 ") == nil)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func add_whileRunning_reachesAWaitingClient() async throws {
        try await withCleanup {
            let service = makeService()
            await service.load(.demo(), source: .demo, name: "Demo")
            await start(service)
            #expect(service.isRunning, "\(service.lastError ?? "")")

            let client = TestEnvironment.service()
            clients.append(client)
            let listenPort = UInt16(TestEnvironment.freePort())
            let parameters = OPCUAService.ReverseConnectParameters(port: listenPort, listenHosts: ["127.0.0.1"],
                                                                    timeout: .seconds(15))
            // The server dials once right away and then only every 15 s, so
            // the client listens first.
            let connecting = Task { try await client.connectReverse(parameters,
                                                                    configuration: TestEnvironment.plainConfiguration) }
            try await Task.sleep(for: .milliseconds(400))
            let url = "opc.tcp://127.0.0.1:\(listenPort)"
            let target = try #require(await service.addReverseConnect(url: url))
            #expect(target.handle != nil, "\(target.lastError ?? "")")
            #expect(target.url == url)
            #expect(service.reverseConnectTargets.map(\.id) == [target.id])
            #expect(service.reverseConnectError == nil)

            try await connecting.value
            #expect(client.isConnected)
            let label = try await client.readValue(of: OPCUANodeId(namespaceIndex: 1, numericId: 1005))
            #expect(label.value.value as? String == "iOPCPlayer Demo", "The model is served over the reverse channel")

            // The same client again (also spelled differently) is refused.
            #expect(await service.addReverseConnect(url: "opc.tcp://127.0.0.1:\(listenPort)/") == nil)
            #expect(service.reverseConnectError != nil)
            #expect(service.reverseConnectTargets.count == 1)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func remove_dropsActiveAndRefusedTargets() async throws {
        try await withCleanup {
            let service = makeService()
            await start(service)
            #expect(service.isRunning, "\(service.lastError ?? "")")

            let active = try #require(await service.addReverseConnect(url: idleClientURL()))
            #expect(active.handle != nil, "\(active.lastError ?? "")")
            // Another computer needs network access, which this server was not started with.
            let refused = try #require(await service.addReverseConnect(url: "opc.tcp://192.0.2.10:4844"))
            #expect(refused.handle == nil)
            let insufficient = NSError(domain: OPCUAErrorDomain, code: Int(0x80E6_0000),
                                       userInfo: [OPCUAStatusCodeErrorKey: NSNumber(value: UInt32(0x80E6_0000))])
            #expect(refused.lastError == SimulationServerService.reverseConnectMessage(for: insufficient),
                    "The bridge's technical text is replaced by the hint about network access")
            #expect(service.reverseConnectTargets.count == 2)

            await service.removeReverseConnect(id: active.id)
            #expect(service.reverseConnectTargets.map(\.id) == [refused.id])
            await service.removeReverseConnect(id: refused.id)
            #expect(service.reverseConnectTargets.isEmpty)
            #expect(service.isRunning)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func stop_clearsTheTargets() async throws {
        try await withCleanup {
            let service = makeService()
            await start(service)
            #expect(service.isRunning, "\(service.lastError ?? "")")
            #expect(await service.addReverseConnect(url: idleClientURL())?.handle != nil)
            #expect(await service.addReverseConnect(url: idleClientURL())?.handle != nil)
            #expect(service.reverseConnectTargets.count == 2)

            await service.stop()
            #expect(!service.isRunning)
            #expect(service.reverseConnectTargets.isEmpty)

            // A new start begins with an empty list and accepts targets again.
            await start(service)
            #expect(service.isRunning, "\(service.lastError ?? "")")
            #expect(service.reverseConnectTargets.isEmpty)
            #expect(await service.addReverseConnect(url: idleClientURL())?.handle != nil)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func modelLoadThatRestartsTheServer_clearsTheTargets() async throws {
        try await withCleanup {
            let service = makeService()
            await service.load(.demo(), source: .demo, name: "Demo")
            await start(service)
            #expect(service.isRunning, "\(service.lastError ?? "")")
            #expect(await service.addReverseConnect(url: idleClientURL())?.handle != nil)

            // Another namespace 1 makes the load restart the server.
            let uri = "http://example.com/iopcplayer/test/reverse/"
            let other = EditableNodeSet(name: "Other", namespaceUri: uri)
            let line = EditableNode(nodeId: "ns=1;i=1", browseName: "1:Line", displayName: "Line", nodeClass: .object)
            line.references = [
                EditableReference(referenceType: "Organizes", isForward: false, targetNodeId: "i=85"),
                EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=61")
            ]
            other.addNode(line)
            #expect(await service.load(other, source: .editor, name: "Other"))
            #expect(service.isRunning, "\(service.lastError ?? "")")
            #expect(service.namespaceArray.dropFirst().first == uri, "The server was rebuilt")
            #expect(service.reverseConnectTargets.isEmpty)

            // A load that keeps the instance keeps its targets.
            #expect(await service.addReverseConnect(url: idleClientURL())?.handle != nil)
            #expect(await service.load(other, source: .editor, name: "Other"))
            #expect(service.reverseConnectTargets.count == 1)
        }
    }
}
