//
//  SimulationServerIntegrationTests.swift
//  OPC_playerTests
//
//  Starts the in-process simulation server on a free port and connects the
//  app's own client (OPCUAService) to it: namespaces, browse, read, write,
//  method call, simulation rules, events, history, port conflicts and a
//  cancelled large load.
//  Author: Lucas Abdulwahed
//

import XCTest
import Darwin
@testable import OPC_player

@MainActor
final class SimulationServerIntegrationTests: XCTestCase {

    private static let nsA = "http://example.com/iopcplayer/test/A/"
    private static let nsB = "http://example.com/iopcplayer/test/B/"

    private var services: [SimulationServerService] = []
    private var clients: [OPCUAService] = []

    override func tearDown() async throws {
        for client in clients { await client.disconnect() }
        for service in services { await service.stop() }
        clients = []
        services = []
        try await super.tearDown()
    }

    // Helpers

    /// A service with throwaway settings (removed after the test), on a
    /// free random port.
    private func makeService() -> SimulationServerService {
        let service = SimulationServerService(defaults: isolatedDefaults(), persistsSecrets: false)
        service.port = TestEnvironment.freePort()
        services.append(service)
        return service
    }

    private func connect(_ service: SimulationServerService) async throws -> OPCUAService {
        let client = TestEnvironment.service()
        client.persistToDatabase = false
        var config = OPCUAClientConfiguration()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        try await client.connect(to: service.endpointURL, configuration: config)
        clients.append(client)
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

    /// Two namespaces, an object, variables (scalar, array, property, enum),
    /// an enum DataType and a method with typed outputs.
    private func makeModel() -> EditableNodeSet {
        let set = EditableNodeSet(name: "IntegrationModel", namespaceUri: Self.nsA)
        set.addNamespace(Self.nsB)

        set.addNode(node("ns=1;i=1000", "1:Device", .object, references: [
            EditableReference(referenceType: "Organizes", isForward: false, targetNodeId: "i=85"),
            EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=58")
        ]))

        let speed = node("ns=2;i=2000", "2:Speed", .variable, parent: "ns=1;i=1000", references: [
            EditableReference(referenceType: "HasComponent", isForward: false, targetNodeId: "ns=1;i=1000")
        ])
        speed.dataType = "Double"
        speed.value = "5.5"
        speed.accessLevel = 3
        set.addNode(speed)

        let setpoints = node("ns=1;i=1002", "1:Setpoints", .variable, parent: "ns=1;i=1000")
        setpoints.dataType = "Int32"
        setpoints.valueRank = 1
        setpoints.value = "1, 2, 3"
        set.addNode(setpoints)

        let precision = node("ns=1;i=1003", "1:Precision", .variable, parent: "ns=1;i=1000", references: [
            EditableReference(referenceType: "HasProperty", isForward: false, targetNodeId: "ns=1;i=1000"),
            EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=68")
        ])
        precision.dataType = "Double"
        precision.value = "2"
        set.addNode(precision)

        let state = node("ns=1;i=3000", "1:PumpState", .dataType, references: [
            EditableReference(referenceType: "HasSubtype", isForward: false, targetNodeId: "i=29")
        ])
        state.enumValues = [EnumValueEntry(name: "Off", value: 0), EnumValueEntry(name: "On", value: 1),
                            EnumValueEntry(name: "Fault", value: 2)]
        set.addNode(state)

        let mode = node("ns=1;i=1004", "1:Mode", .variable, parent: "ns=1;i=1000")
        mode.dataType = "ns=1;i=3000"
        mode.value = "1"
        set.addNode(mode)

        let reset = node("ns=1;i=1005", "1:Reset", .method, parent: "ns=1;i=1000")
        reset.inputArguments = [EditableArgument(name: "Level", dataType: "Int32", valueRank: -1)]
        reset.outputArguments = [EditableArgument(name: "Code", dataType: "Int32", valueRank: -1),
                                 EditableArgument(name: "Text", dataType: "String", valueRank: -1),
                                 EditableArgument(name: "Samples", dataType: "Double", valueRank: 1)]
        set.addNode(reset)
        return set
    }

    // Tests

    func test_model_namespacesBrowseReadWriteAndCall() async throws {
        let service = makeService()
        service.simulateValues = false
        let loaded = await service.load(makeModel(), source: .editor, name: "IntegrationModel")
        XCTAssertTrue(loaded)
        await service.start()
        XCTAssertTrue(service.isRunning, service.lastError ?? "")
        XCTAssertEqual(service.failedNodeCount + service.failedReferenceCount, 0,
                       service.loadFailures.map(\.line).joined(separator: "\n"))
        XCTAssertEqual(Array(service.namespaceArray.prefix(3)),
                       ["http://opcfoundation.org/UA/", Self.nsA, Self.nsB])

        let client = try await connect(service)
        XCTAssertEqual(client.namespaceArray.count >= 3 ? client.namespaceArray[2] : nil, Self.nsB)

        let device = OPCUANodeId(namespaceIndex: 1, numericId: 1000)
        let objects = try await client.browseChildren(of: OPCUANodeId(numericId: 85))
        XCTAssertEqual(objects.filter { $0.nodeId == device }.count, 1, "Placed once, below Objects")
        let children = try await client.browseChildren(of: device)
        let speedId = OPCUANodeId(namespaceIndex: 2, numericId: 2000)
        XCTAssertTrue(children.contains { $0.nodeId == speedId }, "ns=2 node is loaded")

        let speed = try await client.readValue(of: speedId)
        XCTAssertEqual(speed.value.value as? Double, 5.5)
        try await client.writeValue(OPCUAVariant(value: 7.25, type: .double), to: speedId)
        let written = try await client.readValue(of: speedId)
        XCTAssertEqual(written.value.value as? Double, 7.25)

        let setpoints = try await client.readValue(of: OPCUANodeId(namespaceIndex: 1, numericId: 1002))
        XCTAssertTrue(setpoints.value.isArray)
        if case .array(let items) = setpoints.value.typedValue {
            let numbers: [Int32] = items.compactMap { if case .int32(let v) = $0 { v } else { nil } }
            XCTAssertEqual(numbers, [1, 2, 3])
        } else {
            XCTFail("Setpoints is not an array: \(setpoints.value)")
        }

        let enumChildren = try await client.browseChildren(of: OPCUANodeId(namespaceIndex: 1, numericId: 3000))
        XCTAssertTrue(enumChildren.contains { $0.browseName.hasSuffix("EnumStrings") }, "EnumStrings is synthesized")

        let outputs = try await client.callMethod(methodId: OPCUANodeId(namespaceIndex: 1, numericId: 1005),
                                                  objectId: device,
                                                  arguments: [OPCUAVariant(value: Int32(3), type: .int32)])
        XCTAssertEqual(outputs.count, 3)
        XCTAssertEqual(outputs.first?.value as? Int32, 0, "Typed default instead of null")
        XCTAssertEqual(outputs.count > 1 ? outputs[1].value as? String : nil, "")
        XCTAssertEqual(outputs.last?.isArray, true)
    }

    func test_simulation_skipsPropertiesAndRespectsClientWrites() async throws {
        let service = makeService()
        service.simulationInterval = 100
        await service.load(makeModel(), source: .editor, name: "IntegrationModel")
        await service.start()
        XCTAssertTrue(service.isRunning, service.lastError ?? "")
        let client = try await connect(service)

        let speedId = OPCUANodeId(namespaceIndex: 2, numericId: 2000)
        let precisionId = OPCUANodeId(namespaceIndex: 1, numericId: 1003)
        let modeId = OPCUANodeId(namespaceIndex: 1, numericId: 1004)
        let first = try await client.readValue(of: speedId).value.value as? Double
        try await Task.sleep(for: .milliseconds(600))
        let second = try await client.readValue(of: speedId).value.value as? Double
        XCTAssertNotEqual(first, second, "Speed is animated")
        let precision = try await client.readValue(of: precisionId).value.value as? Double
        XCTAssertEqual(precision, 2, "Properties stay static")
        for _ in 0..<5 {
            let mode = try await client.readValue(of: modeId).value.value as? Int32
            XCTAssertTrue([0, 1, 2].contains(mode ?? -1), "Enums only take their defined values")
            try await Task.sleep(for: .milliseconds(120))
        }

        try await client.writeValue(OPCUAVariant(value: 42.0, type: .double), to: speedId)
        try await Task.sleep(for: .milliseconds(500))
        let kept = try await client.readValue(of: speedId).value.value as? Double
        XCTAssertEqual(kept, 42.0, "A client write pauses the simulation of that variable")
        await service.resumeSimulation()
        try await Task.sleep(for: .milliseconds(400))
        let resumed = try await client.readValue(of: speedId).value.value as? Double
        XCTAssertNotEqual(resumed, 42.0)
    }

    func test_demo_eventsCarryTime_alarmLoads_andHistoryRecords() async throws {
        let service = makeService()
        service.simulationInterval = 100
        service.simulateEvents = true
        await service.load(.demo(), source: .demo, name: "Demo")
        await service.start()
        XCTAssertTrue(service.isRunning, service.lastError ?? "")
        XCTAssertEqual(service.failedNodeCount + service.failedReferenceCount, 0,
                       service.loadFailures.map(\.line).joined(separator: "\n"))
        XCTAssertEqual(service.loadedNodeCount, 7)
        let client = try await connect(service)

        let device = OPCUANodeId(namespaceIndex: 1, numericId: 1000)
        let children = try await client.browseChildren(of: device)
        XCTAssertTrue(children.contains { $0.displayName == "OverTemperatureAlarm" || $0.browseName.hasSuffix("OverTemperatureAlarm") },
                      "The alarm condition is created")

        let subscription = try await client.createSubscription(publishingInterval: 200)
        _ = try await client.createEventMonitor(nodeId: OPCUANodeId(numericId: 2253), subscriptionId: subscription)
        let deadline = Date().addingTimeInterval(8)
        while client.recentEvents.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        let event = try XCTUnwrap(client.recentEvents.first)
        if case .dateTime(let time) = event.fields["Time"]?.typedValue {
            XCTAssertLessThan(abs(time.timeIntervalSinceNow), 30, "Time is set by the server")
        } else {
            XCTFail("Event without Time: \(event.fields)")
        }

        let temperature = OPCUANodeId(namespaceIndex: 1, numericId: 1003)
        try await Task.sleep(for: .milliseconds(600))
        let history = try await client.readHistoryRaw(nodeId: temperature,
                                                      startTime: Date().addingTimeInterval(-60),
                                                      endTime: Date().addingTimeInterval(5))
        XCTAssertFalse(history.isEmpty, "Historizing variables keep their values")
    }

    func test_start_onBusyPort_reportsConflict_andRestartWorks() async throws {
        let service = makeService()
        let port = service.port
        let listener = try XCTUnwrap(Self.listen(on: UInt16(port)))
        await service.start()
        XCTAssertFalse(service.isRunning)
        XCTAssertEqual(service.startFailure, .portInUse(port))
        Darwin.close(listener)

        await service.load(.demo(), source: .demo, name: "Demo")
        await service.start()
        XCTAssertTrue(service.isRunning, service.lastError ?? "")
        let client = try await connect(service)
        await client.disconnect()
        await service.stop()
        // Immediately again on the same port (sockets in TIME_WAIT).
        await service.start()
        XCTAssertTrue(service.isRunning, service.lastError ?? "")
        XCTAssertEqual(service.port, port)
    }

    func test_largeModel_loadsWithProgress_servesClients_andCancelLeavesNoModel() async throws {
        let service = makeService()
        service.simulateValues = false
        await service.start()
        XCTAssertTrue(service.isRunning, service.lastError ?? "")

        // A small model with the same namespace 1 first: the large load then
        // runs live on the server (chunked, cancellable) instead of the
        // restart path that rebuilds the instance.
        let small = EditableNodeSet(name: "Small", namespaceUri: Self.nsA)
        small.addNode(node("ns=1;i=1", "1:Root", .object, references: [
            EditableReference(referenceType: "Organizes", isForward: false, targetNodeId: "i=85")
        ]))
        let smallLoaded = await service.load(small, source: .editor, name: "Small")
        XCTAssertTrue(smallLoaded)
        XCTAssertTrue(service.isRunning, service.lastError ?? "")
        XCTAssertEqual(service.namespaceArray.count > 1 ? service.namespaceArray[1] : nil, Self.nsA)
        let client = try await connect(service)

        let set = EditableNodeSet(name: "Large", namespaceUri: Self.nsA)
        set.addNode(node("ns=1;i=1", "1:Root", .object, references: [
            EditableReference(referenceType: "Organizes", isForward: false, targetNodeId: "i=85")
        ]))
        for i in 0..<30_000 {
            let v = node("ns=1;i=\(10 + i)", "1:V\(i)", .variable, parent: "ns=1;i=1")
            v.dataType = "Double"
            v.value = "\(i)"
            set.addNode(v)
        }

        let loadTask = Task { await service.load(set, source: .editor, name: "Large") }
        let deadline = Date().addingTimeInterval(30)
        while (service.loadProgress?.done ?? 0) == 0 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(service.isLoading, "The load is still running")

        // The worker gets the EventLoop between chunks, so the session is served.
        let readStarted = Date()
        let serverState = try await client.readValue(of: OPCUANodeId(numericId: 2259))
        XCTAssertTrue(serverState.status.isGood)
        if service.isLoading {
            XCTAssertLessThan(Date().timeIntervalSince(readStarted), 2, "Read answered during the load")
        }

        service.cancelLoad()
        let completed = await loadTask.value
        XCTAssertFalse(completed, "The load was cancelled")
        XCTAssertNil(service.loadedModel)
        XCTAssertEqual(service.loadedNodeCount, 0, "A cancelled load leaves no half model behind")
        XCTAssertTrue(service.isRunning)
        let objects = try await client.browseChildren(of: OPCUANodeId(numericId: 85))
        XCTAssertFalse(objects.contains { $0.nodeId.namespaceIndex == 1 }, "No model node is left below Objects")

        let started = Date()
        let loaded = await service.load(set, source: .editor, name: "Large")
        XCTAssertTrue(loaded)
        XCTAssertEqual(service.loadedNodeCount, 30_001)
        XCTAssertLessThan(Date().timeIntervalSince(started), 60)
        let value = try await client.readValue(of: OPCUANodeId(namespaceIndex: 1, numericId: 10 + 123))
        XCTAssertEqual(value.value.value as? Double, 123)
    }

    func test_structuredDataType_hasDefinition_andEventTypeAndSourceAreSelectable() async throws {
        let service = makeService()
        service.simulateValues = false
        service.simulationInterval = 100
        let set = EditableNodeSet(name: "Typed", namespaceUri: Self.nsA)
        let point = node("ns=1;i=7000", "1:Setpoint", .dataType, references: [
            EditableReference(referenceType: "HasSubtype", isForward: false, targetNodeId: "i=22"),
            EditableReference(referenceType: "HasEncoding", isForward: true, targetNodeId: "ns=1;i=7001")
        ])
        point.structureFields = [
            StructureField(name: "Value", dataType: "Double"),
            StructureField(name: "Tags", dataType: "String", valueRank: 1),
            StructureField(name: "Note", dataType: "LocalizedText", isOptional: true),
            StructureField(name: "Extra", dataType: "BaseDataType")
        ]
        set.addNode(point)
        set.addNode(node("ns=1;i=7001", "Default Binary", .object, references: [
            EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=76")
        ]))
        set.addNode(node("ns=1;i=7100", "1:OverheatEventType", .objectType, references: [
            EditableReference(referenceType: "HasSubtype", isForward: false, targetNodeId: "i=2041")
        ]))
        set.addNode(node("ns=1;i=7200", "1:Pump", .object, references: [
            EditableReference(referenceType: "Organizes", isForward: false, targetNodeId: "i=85"),
            EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=58")
        ]))

        let loaded = await service.load(set, source: .editor, name: "Typed")
        XCTAssertTrue(loaded)
        XCTAssertEqual(service.eventTypeChoices.map(\.nodeId), ["ns=1;i=7100"])
        XCTAssertTrue(service.eventSourceChoices.contains { $0.nodeId == "ns=1;i=7200" })
        service.simEventType = "ns=1;i=7100"
        service.simEventSource = "ns=1;i=7200"
        service.simulateEvents = true
        await service.start()
        XCTAssertTrue(service.isRunning, service.lastError ?? "")
        XCTAssertEqual(service.failedNodeCount + service.failedReferenceCount, 0,
                       service.loadFailures.map(\.line).joined(separator: "\n"))
        let client = try await connect(service)

        // Attribute 23 = DataTypeDefinition.
        let definition = try await client.readAttribute(23, of: OPCUANodeId(namespaceIndex: 1, numericId: 7000))
        XCTAssertTrue(definition.status.isGood, "StructureDefinition is served: \(definition.status)")
        XCTAssertFalse(definition.value.typedValue.isNull)

        let subscription = try await client.createSubscription(publishingInterval: 200)
        _ = try await client.createEventMonitor(nodeId: OPCUANodeId(numericId: 2253), subscriptionId: subscription)
        let deadline = Date().addingTimeInterval(10)
        while !client.recentEvents.contains(where: { $0.sourceName == "Pump" }) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        let event = try XCTUnwrap(client.recentEvents.first { $0.sourceName == "Pump" },
                                  "Event with the chosen source: \(client.recentEvents.map(\.fields))")
        XCTAssertTrue(event.fields["EventType"]?.typedValue.plainText.contains("7100") ?? false,
                      "\(String(describing: event.fields["EventType"]))")
    }

    func test_requireLogin_withoutPassword_refusesToStart() async {
        let service = makeService()
        service.requireLogin = true
        service.loginPassword = ""
        XCTAssertEqual(service.startBlocker, .loginNeedsPassword)
        await service.start()
        XCTAssertFalse(service.isRunning, "No silent fallback to anonymous sessions")
        XCTAssertEqual(service.startFailure, .loginNeedsPassword)
        XCTAssertNotNil(service.lastError)
        XCTAssertEqual(SimulationServerService.securityRefusal(requireLogin: false, password: "", allowRemote: false,
                                                               encryption: false), nil)
        XCTAssertEqual(SimulationServerService.securityRefusal(requireLogin: true, password: "x", allowRemote: true,
                                                               encryption: false), .remoteAccessNeedsSecurity)
    }

    func test_modeledMandatoryChildAndArgumentNodes_areNotDuplicated() async throws {
        let service = makeService()
        service.simulateValues = false
        let set = EditableNodeSet(name: "Imported", namespaceUri: Self.nsA)
        set.addNode(node("ns=1;i=5000", "1:Line", .object, references: [
            EditableReference(referenceType: "Organizes", isForward: false, targetNodeId: "i=85")
        ]))
        // Child listed before its AnalogItem parent; EURange is mandatory in the type.
        let range = node("ns=1;i=5002", "EURange", .variable, references: [
            EditableReference(referenceType: "HasProperty", isForward: false, targetNodeId: "ns=1;i=5001"),
            EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=68")
        ])
        range.dataType = "i=884"
        range.value = "0..100"
        set.addNode(range)
        let level = node("ns=1;i=5001", "1:Level", .variable, references: [
            EditableReference(referenceType: "HasComponent", isForward: false, targetNodeId: "ns=1;i=5000"),
            EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=2368")
        ])
        level.dataType = "Double"
        level.value = "12.5"
        set.addNode(level)
        // Imported method with its InputArguments property as a separate node.
        let args = node("ns=1;i=6101", "InputArguments", .variable, references: [
            EditableReference(referenceType: "HasProperty", isForward: false, targetNodeId: "ns=1;i=6100"),
            EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=68")
        ])
        set.addNode(args)
        let method = node("ns=1;i=6100", "1:Calibrate", .method, references: [
            EditableReference(referenceType: "HasComponent", isForward: false, targetNodeId: "ns=1;i=5000")
        ])
        method.inputArguments = [EditableArgument(name: "Offset", dataType: "Double", valueRank: -1)]
        set.addNode(method)

        await service.load(set, source: .file(URL(fileURLWithPath: "/tmp/Imported.xml")), name: "Imported")
        await service.start()
        XCTAssertTrue(service.isRunning, service.lastError ?? "")
        XCTAssertEqual(service.failedNodeCount + service.failedReferenceCount, 0,
                       service.loadFailures.map(\.line).joined(separator: "\n"))
        let client = try await connect(service)

        let levelChildren = try await client.browseChildren(of: OPCUANodeId(namespaceIndex: 1, numericId: 5001))
        XCTAssertEqual(levelChildren.filter { $0.browseName.hasSuffix("EURange") }.count, 1,
                       "The modeled EURange replaces the type's mandatory one")
        let euRange = try await client.readValue(of: OPCUANodeId(namespaceIndex: 1, numericId: 5002))
        XCTAssertTrue(euRange.status.isGood)
        XCTAssertFalse(euRange.value.description.isEmpty)

        let methodChildren = try await client.browseChildren(of: OPCUANodeId(namespaceIndex: 1, numericId: 6100))
        XCTAssertEqual(methodChildren.filter { $0.browseName.hasSuffix("InputArguments") }.map(\.nodeId),
                       [OPCUANodeId(namespaceIndex: 1, numericId: 6101)], "Modeled argument NodeId is kept")
    }

    func test_encryptedEndpoint_withUserLogin() async throws {
        let service = makeService()
        service.enableEncryption = true
        service.requireLogin = true
        service.loginUsername = "operator"
        service.loginPassword = "secret-\(UUID().uuidString.prefix(8))"
        await service.load(.demo(), source: .demo, name: "Demo")
        await service.start()
        XCTAssertTrue(service.isRunning, service.lastError ?? "")
        XCTAssertTrue(service.endpoints.contains {
            $0.securityPolicyUri.hasSuffix("#Basic256Sha256") && $0.securityMode == 3
        }, "\(service.endpoints)")
        XCTAssertTrue(service.endpoints.allSatisfy { !$0.userTokenTypes.contains(0) }, "No anonymous login")

        // The run's temporary certificate store (TestPaths.pki), never the
        // app's Application Support; trust the server certificate the way
        // the TOFU sheet would.
        XCTAssertTrue(CertificateTrustStore.pkiDir.path.hasPrefix(TestPaths.root.path), CertificateTrustStore.pkiDir.path)
        let directory = CertificateTrustStore.pkiDir.appendingPathComponent("simserver", isDirectory: true)
        let certificates = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
            .filter { $0.lastPathComponent.hasSuffix("_cert.der") }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
        let serverCertificate = try XCTUnwrap(certificates.first)

        let client = TestEnvironment.service()
        client.persistToDatabase = false
        var config = OPCUAClientConfiguration()
        config.securityMode = .signAndEncrypt
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#Basic256Sha256"
        config.certificatePath = CertificateTrustStore.ownCertPath
        config.privateKeyPath = CertificateTrustStore.ownKeyPath
        config.trustListPaths = [serverCertificate.path]
        config.authType = .userPassword
        config.username = "operator"
        config.password = service.loginPassword
        try await client.connect(to: service.endpointURL, configuration: config)
        clients.append(client)
        let value = try await client.readValue(of: OPCUANodeId(namespaceIndex: 1, numericId: 1005))
        XCTAssertEqual(value.value.value as? String, "iOPCPlayer Demo")
    }

    func test_pubSubLoopback_receivesOwnDataSet() async throws {
        try XCTSkipUnless(TestEnvironment.multicastAvailable,
                          "This Mac has no network interface that can send UDP multicast.")
        let service = makeService()
        service.simulationInterval = 100
        let udpPort = Int.random(in: 20_000...30_000)
        service.pubMulticastUrl = "opc.udp://224.0.0.22:\(udpPort)/"
        service.subMulticastUrl = service.pubMulticastUrl
        service.pubInterval = 100
        await service.load(.demo(), source: .demo, name: "Demo")
        await service.start()
        XCTAssertTrue(service.isRunning, service.lastError ?? "")
        service.publishViaPubSub = true
        service.subscribeViaPubSub = true
        let poll = Task { await service.pollDiagnostics() }
        defer { poll.cancel() }
        // Generous: the loop ends at the first DataSet; sanitizer runs are much slower.
        let deadline = Date().addingTimeInterval(20)
        func logContains(_ text: String) -> Bool { service.serverLog.contains { $0.contains(text) } }
        while service.subscriberReceivedCount == 0 && Date() < deadline
                && !logContains(TestEnvironment.multicastRefusedLog) && !logContains(TestEnvironment.localNetworkBlockedLog) {
            try await Task.sleep(for: .milliseconds(200))
        }
        if logContains(TestEnvironment.multicastRefusedLog) {
            throw XCTSkip("This Mac has no network interface that can send UDP multicast.")
        }
        if service.subscriberReceivedCount == 0, logContains(TestEnvironment.localNetworkBlockedLog) {
            throw XCTSkip("macOS has not granted this test host local network access (e.g. a sanitizer build).")
        }
        XCTAssertTrue(service.isPublishing, service.lastError ?? "")
        XCTAssertTrue(service.isSubscribing, service.lastError ?? "")
        XCTAssertGreaterThan(service.subscriberReceivedCount, 0, "The loopback subscriber receives the DataSet")
        service.publishViaPubSub = false
        service.subscribeViaPubSub = false
    }

    /// A listener like a default open62541 server (SO_REUSEADDR + SO_REUSEPORT).
    private static func listen(on port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 4) == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }
}
