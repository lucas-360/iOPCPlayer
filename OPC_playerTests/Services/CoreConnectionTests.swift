//
//  CoreConnectionTests.swift
//  OPC_playerTests
//
//  Connection-level core APIs against the in-process simulation server:
//  reverse connect through OPCUAService (None and Sign/Basic256Sha256, and
//  a failed manual reconnect followed by a forward connect), connections
//  added in the background of the pool, the selectable event notifier,
//  remote node management through MainViewModel, the clamped default
//  publishing interval and the History hand-off of NavigationState.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class CoreConnectionTests: XCTestCase {

    private var server: OPCUASimulationServer!
    private var serverPort: UInt16 = 0
    private var services: [OPCUAService] = []
    private var temporaryDirectories: [URL] = []

    private var forwardURL: String { "opc.tcp://localhost:\(serverPort)" }

    override func setUp() async throws {
        try await super.setUp()
        server = OPCUASimulationServer()
        serverPort = try CoreAPITests.freePort()
    }

    override func tearDown() async throws {
        for service in services { await service.disconnect() }
        services = []
        server?.stop()
        server = nil
        for directory in temporaryDirectories { try? FileManager.default.removeItem(at: directory) }
        try await super.tearDown()
    }

    // Reverse connect

    func test_reverseConnect_none_activatesThroughTheService() async throws {
        try server.start(onPort: serverPort)
        let expectedUri = try await serverApplicationUri()
        let service = makeService()
        let listenPort = try CoreAPITests.freePort()
        let parameters = OPCUAService.ReverseConnectParameters(port: listenPort, listenHosts: ["127.0.0.1"],
                                                                timeout: .seconds(10), expectedServerUri: expectedUri)
        let handle = try await reverseConnect(service, parameters: parameters, configuration: Self.noneConfiguration)
        defer { server.removeReverseConnect(handle) }

        XCTAssertTrue(service.isConnected)
        XCTAssertEqual(service.reverseParameters, parameters)
        XCTAssertNil(service.lastConnectStatus)
        let state = try await service.readValue(of: OPCUANodeId(numericId: 2259))
        XCTAssertEqual(state.value.typedValue.numericValue, 0, "ServerState Running over the reverse channel")
    }

    func test_reverseConnect_signBasic256Sha256_activatesAfterTheEndpointChannel() async throws {
        XCTAssertTrue(CertificateTrustStore.ensureClientCertificate())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("core-rc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryDirectories.append(directory)
        let security = SimSecuritySettings(enableEncryption: true, allowNoneEndpoint: true, allowAnonymous: true,
                                           users: [:], allowRemote: false, acceptAllClientCertificates: true).bridged()
        security.certificateDirectory = directory.path
        server.setSecurityConfiguration(security)
        try server.start(onPort: serverPort)
        let certificate = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasSuffix("_cert.der") })

        var config = OPCUAClientConfiguration()
        config.securityMode = .sign
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#Basic256Sha256"
        config.certificatePath = CertificateTrustStore.ownCertPath
        config.privateKeyPath = CertificateTrustStore.ownKeyPath
        config.trustListPaths = [certificate.path]
        let service = makeService()
        let listenPort = try CoreAPITests.freePort()
        let handle = try await reverseConnect(
            service, parameters: OPCUAService.ReverseConnectParameters(port: listenPort, listenHosts: ["127.0.0.1"],
                                                                        timeout: .seconds(15)),
            configuration: config)
        defer { server.removeReverseConnect(handle) }

        XCTAssertTrue(service.isConnected)
        XCTAssertEqual(service.serverInfo?.endpoints.isEmpty, false)
        _ = try await service.readValue(of: OPCUANodeId(numericId: 2258))
    }

    func test_failedManualReverseReconnect_thenForwardConnect_reconnectsForward() async throws {
        try server.start(onPort: serverPort)
        let service = makeService()
        let listenPort = try CoreAPITests.freePort()
        let parameters = OPCUAService.ReverseConnectParameters(port: listenPort, listenHosts: ["127.0.0.1"],
                                                                timeout: .seconds(2))
        let handle = try await reverseConnect(service, parameters: parameters, configuration: Self.noneConfiguration)
        server.removeReverseConnect(handle)

        // Nobody dials in any more: the manual reconnect listens and times out.
        do {
            try await service.reconnectPreservingSubscriptions()
            XCTFail("No server connects back")
        } catch {
            XCTAssertNotNil(service.lastConnectStatus)
        }
        try await service.connect(to: forwardURL, configuration: Self.noneConfiguration)
        XCTAssertNil(service.reverseParameters)

        let started = ContinuousClock.now
        try await service.reconnectPreservingSubscriptions()
        XCTAssertTrue(service.isConnected)
        XCTAssertNil(service.reverseParameters, "Dialed forward, not listening on the old port")
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2), "No reverse wait")
    }

    // Connection pool

    func test_poolConnectionAddedInBackground_becomesActiveOnlyAfterConnecting() async throws {
        try server.start(onPort: serverPort)
        let navigation = TestEnvironment.navigationState()
        let pool = TestEnvironment.pool()
        pool.attach(navigationState: navigation)
        let first = pool.activeID
        try await pool.activeViewModel.opcuaService.connect(to: forwardURL, configuration: Self.noneConfiguration)
        services.append(pool.activeViewModel.opcuaService)
        try await waitUntil { pool.activeViewModel.hasEverConnected }

        let added = TestEnvironment.addConnection(to: pool, navigationState: navigation, activate: false)
        XCTAssertEqual(pool.connections.count, 2)
        XCTAssertEqual(pool.activeID, first, "The visible connection stays")
        XCTAssertEqual(pool.pendingActivationID, added.id)
        XCTAssertFalse(added.viewModel.isActiveConnection)

        pool.discardIfUnused(navigationState: navigation)
        XCTAssertEqual(pool.connections.count, 1)
        XCTAssertEqual(pool.activeID, first)
        XCTAssertNil(pool.pendingActivationID)

        let again = TestEnvironment.addConnection(to: pool, navigationState: navigation, activate: false)
        services.append(again.viewModel.opcuaService)
        try await again.viewModel.opcuaService.connect(to: forwardURL, configuration: Self.noneConfiguration)
        try await waitUntil { pool.activeID == again.id }
        XCTAssertTrue(again.viewModel.isActiveConnection)
        XCTAssertNil(pool.pendingActivationID)

        await pool.close(again.id, navigationState: navigation)
        XCTAssertEqual(pool.connections.map(\.id), [first])
        XCTAssertEqual(pool.activeID, first)
    }

    // Event notifier

    func test_eventMonitorConfig_notifierIsPartOfTheFilter() {
        var config = EventMonitorConfig()
        XCTAssertEqual(config.notifier, .server)
        let original = config
        config.notifier = .objects
        config.notifierName = "Objects"
        XCTAssertFalse(config.isEquivalent(to: original))
        var renamed = original
        renamed.notifierName = "Plant"
        XCTAssertTrue(renamed.isEquivalent(to: original), "The name is not sent")
    }

    func test_applyEventMonitor_sendsTheNotifier() async throws {
        try server.start(onPort: serverPort)
        let main = TestEnvironment.mainViewModel()
        services.append(main.opcuaService)
        main.opcuaService.persistToDatabase = false
        try await main.opcuaService.connect(to: forwardURL, configuration: Self.noneConfiguration)
        let subscriptions = main.subscriptionVM

        subscriptions.eventMonitorDraft.notifier = OPCUANodeId(namespaceIndex: 1, stringId: "Core.NoSuchNotifier")
        let rejected = await subscriptions.applyEventMonitor(refreshConditions: false)
        XCTAssertFalse(rejected, "An unknown notifier node is refused by the server")
        XCTAssertNil(subscriptions.eventMonitor)

        subscriptions.eventMonitorDraft.notifier = .server
        let started = await subscriptions.applyEventMonitor(refreshConditions: false)
        XCTAssertTrue(started)
        XCTAssertEqual(subscriptions.eventMonitor?.config.notifier, .server)
    }

    // MainViewModel

    func test_remoteNodeManagement_forwardsToTheBrowser() async throws {
        try server.start(onPort: serverPort)
        let main = TestEnvironment.mainViewModel()
        services.append(main.opcuaService)
        main.opcuaService.persistToDatabase = false
        try await main.opcuaService.connect(to: forwardURL, configuration: Self.noneConfiguration)
        let objects = BrowseTreeNode(nodeId: .objects, browseName: "Objects", displayName: "Objects", nodeClass: .object)

        await main.addRemoteNode(under: objects, isVariable: false, nodeId: "ns=1;s=Core.Added",
                                 browseName: "Added", displayName: "", dataType: "")
        XCTAssertFalse(main.showError, main.errorMessage ?? "")
        let added = OPCUANodeId(namespaceIndex: 1, stringId: "Core.Added")
        let info = try await main.opcuaService.readNodeInfo(of: added)
        XCTAssertEqual(info.browseName, "1:Added", "BrowseName in the requested NodeId's namespace")

        let node = BrowseTreeNode(nodeId: added, browseName: "1:Added", displayName: "Added", nodeClass: .object)
        node.parent = objects
        await main.deleteRemoteNode(node)
        let children = try await main.opcuaService.browseChildren(of: .objects)
        XCTAssertFalse(children.contains { $0.nodeId == added })

        await main.addRemoteNode(under: objects, isVariable: false, nodeId: "ns=1;x=bad", browseName: "X",
                                 displayName: "", dataType: "")
        XCTAssertTrue(main.showError, "An invalid NodeId is reported, not replaced by ns=1")
    }

    func test_createSubscription_usesTheClampedSettingsInterval() async throws {
        try server.start(onPort: serverPort)
        let defaults = isolatedDefaults()
        defaults.set(1.0, forKey: "defaultPublishingInterval")
        let main = TestEnvironment.mainViewModel(defaults)
        services.append(main.opcuaService)
        try await main.opcuaService.connect(to: forwardURL, configuration: Self.noneConfiguration)
        // The settings are read when the subscription is created.
        await AppSettings.$store.withValue(AppSettings.Store(defaults: defaults)) {
            await main.createSubscription()
        }
        XCTAssertEqual(main.opcuaService.subscriptions.first?.publishingInterval, 50)
    }

    // Simulation server model values

    func test_simulationServer_takesTypedArraysAndMatrixShapes() throws {
        func variable(_ name: String, dataType: UInt32, valueRank: Int32, value: OPCVariant) throws {
            let descriptor = OPCServerNodeDescriptor()
            descriptor.nodeId = OPCNodeId(namespace: 1, stringId: name)
            descriptor.browseName = name
            descriptor.displayName = name
            descriptor.nodeClass = .variable
            descriptor.parentNodeId = OPCNodeId.objectsFolder()
            descriptor.referenceToParent = OPCNodeId(namespace: 0, numericId: 35)
            descriptor.typeDefinition = OPCNodeId(namespace: 0, numericId: 63)
            descriptor.dataType = OPCNodeId(namespace: 0, numericId: dataType)
            descriptor.valueRank = valueRank
            descriptor.accessLevel = 3
            descriptor.value = value
            try server.addNode(descriptor)
        }
        let matrix = OPCVariant(array: (1...6).map { NSNumber(value: Int32($0)) }, type: .int32, arrayDimensions: [2, 3])
        try variable("Core.Matrix", dataType: 6, valueRank: 2, value: matrix)
        try variable("Core.Doubles", dataType: 11, valueRank: 1,
                     value: OPCVariant(array: [NSNumber(value: 1.5), NSNumber(value: 2.5)], type: .double))
        // Text literals for another DataType are still parsed per element.
        try variable("Core.Literals", dataType: 6, valueRank: 1,
                     value: OPCVariant(array: ["4", "5"], type: .string))
        try server.start(onPort: serverPort)
        XCTAssertEqual(server.loadFailureDescriptions, [])

        let client = OPCUAClient()
        defer { client.disconnect() }
        try client.connect(toEndpoint: forwardURL)
        let shaped = OPCUAVariant(from: try client.readValue(ofNode: OPCNodeId(namespace: 1, stringId: "Core.Matrix")).value)
        XCTAssertEqual(shaped.arrayDimensions, [2, 3], "The value's shape is used when the descriptor has none")
        XCTAssertEqual(shaped.typedValue.description, "[1, 2, 3, 4, 5, 6]")
        let doubles = OPCUAVariant(from: try client.readValue(ofNode: OPCNodeId(namespace: 1, stringId: "Core.Doubles")).value)
        XCTAssertEqual(doubles.builtinType, .double)
        XCTAssertEqual(doubles.typedValue.description, "[1.5, 2.5]")
        let literals = OPCUAVariant(from: try client.readValue(ofNode: OPCNodeId(namespace: 1, stringId: "Core.Literals")).value)
        XCTAssertEqual(literals.builtinType, .int32)
        XCTAssertEqual(literals.typedValue.description, "[4, 5]")
    }

    // History hand-off

    func test_historyRequest_switchesToHistoryAndIsTakenOnce() {
        let navigation = TestEnvironment.navigationState()
        let range = Date(timeIntervalSince1970: 0)...Date(timeIntervalSince1970: 60)
        let request = NavigationState.HistoryRequest(nodeIds: [.server], displayNames: ["Server"], source: .server,
                                                     range: range)
        navigation.openHistory(request)
        XCTAssertEqual(navigation.selectedTab, .history)
        let taken = navigation.takeHistoryRequest()
        XCTAssertEqual(taken, request)
        XCTAssertEqual(taken?.range, range)
        XCTAssertNil(navigation.historyRequest)
        XCTAssertNil(navigation.takeHistoryRequest())
    }

    // Helpers

    private static var noneConfiguration: OPCUAClientConfiguration {
        var config = OPCUAClientConfiguration()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        return config
    }

    private func makeService() -> OPCUAService {
        let service = TestEnvironment.service()
        service.persistToDatabase = false
        services.append(service)
        return service
    }

    private func serverApplicationUri() async throws -> String {
        let endpoints = try await OPCUAService.discoverEndpoints(at: forwardURL)
        return try XCTUnwrap(endpoints.first?.serverApplicationUri)
    }

    /// Starts listening, then lets the server dial in; returns its handle.
    private func reverseConnect(_ service: OPCUAService, parameters: OPCUAService.ReverseConnectParameters,
                                configuration: OPCUAClientConfiguration) async throws -> UInt64 {
        let connecting = Task { try await service.connectReverse(parameters, configuration: configuration) }
        try await Task.sleep(for: .milliseconds(300))
        let handle = try server.addReverseConnect(to: "opc.tcp://127.0.0.1:\(parameters.port)")
        try await connecting.value
        return handle
    }

    private func waitUntil(timeout: Duration = .seconds(15), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Condition not met in time") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
