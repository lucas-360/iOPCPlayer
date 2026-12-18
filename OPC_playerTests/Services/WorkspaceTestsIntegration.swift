//
//  WorkspaceTestsIntegration.swift
//  OPC_playerTests
//
//  Workspaces against the in-process simulation server: applying creates
//  the subscriptions and items with their parameters (bulk), unknown
//  namespaces are reported, the snapshot round-trips, and the automatic
//  per-server workspace is saved on disconnect and offered on the next
//  connect.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Darwin
import XCTest
@testable import OPC_player

@MainActor
final class WorkspaceTestsIntegration: XCTestCase {
    private var server: OPCUASimulationServer!
    private var url = ""
    private var port: UInt16 = 0
    private var directory: URL!
    /// Store, services, pools and navigation states keep their settings
    /// (logged nodes, default subscriptions, recent servers) in a suite of
    /// this test, never in the user's settings.
    private lazy var defaults: UserDefaults = isolatedDefaults()
    /// Disconnected in tearDown, also when a test stops early.
    private var services: [OPCUAService] = []

    private static var noSecurity: OPCUAClientConfiguration {
        var config = OPCUAClientConfiguration()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        return config
    }

    override func setUp() async throws {
        try await super.setUp()
        server = OPCUASimulationServer()
        port = try Self.freePort()
        // A PLC-like tag in the server's own namespace (ns=1).
        let pump = OPCServerNodeDescriptor()
        pump.nodeId = OPCNodeId(namespace: 1, stringId: "Pump")
        pump.browseName = "Pump"
        pump.browseNameNamespace = 1
        pump.displayName = "Pump"
        pump.nodeClass = .variable
        pump.parentNodeId = OPCNodeId.objectsFolder()
        pump.referenceToParent = OPCNodeId(namespace: 0, numericId: 35)
        pump.typeDefinition = OPCNodeId(namespace: 0, numericId: 63)
        pump.dataType = OPCNodeId(namespace: 0, numericId: 11)
        pump.valueRank = -1
        pump.accessLevel = 3
        try server.addNode(pump)
        try server.start(onPort: port)
        url = "opc.tcp://localhost:\(port)"
        directory = FileManager.default.temporaryDirectory.appending(path: "ws-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        for service in services { await service.disconnect() }
        services = []
        server?.stop()
        server = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try await super.tearDown()
    }

    private func workspace() -> WorkspaceServer {
        WorkspaceServer(
            connection: WorkspaceConnection(url: url, securityMode: WorkspaceConnection.SecurityMode.none),
            namespaceUris: [],
            subscriptions: [
                WorkspaceSubscription(publishingInterval: 200, priority: 3, items: [
                    WorkspaceItem(nodeId: "nsu=http://opcfoundation.org/UA/;i=2258", displayName: "CurrentTime",
                                  samplingInterval: 150, queueSize: 4, discardOldest: false),
                    WorkspaceItem(nodeId: "i=2267", displayName: "ServiceLevel", samplingInterval: 500, queueSize: 1,
                                  monitoringMode: .disabled),
                    WorkspaceItem(nodeId: "nsu=urn:not-on-this-server;s=X", displayName: "Foreign",
                                  samplingInterval: 100, queueSize: 1),
                ]),
                WorkspaceSubscription(publishingInterval: 1000, publishingEnabled: false, items: [
                    WorkspaceItem(nodeId: "i=2258", displayName: "CurrentTime slow", samplingInterval: 1000, queueSize: 1),
                ]),
            ],
            defaultSubscriptionIndex: 1,
            loggedNodes: ["i=2267"])
    }

    func test_apply_createsItemsWithParameters_andReportsUnknownNamespace() async throws {
        let service = TestEnvironment.service(defaults)
        service.persistToDatabase = false
        services.append(service)
        try await service.connect(to: url, configuration: Self.noSecurity)

        let plan = WorkspaceApplyPlan.make(from: workspace(), namespaces: service.namespaceArray)
        let report = await service.applyWorkspace(plan)

        XCTAssertEqual(report.subscriptionsCreated, 2)
        XCTAssertEqual(report.created, 3)
        XCTAssertEqual(report.issues.map(\.reason), [.unknownNamespace("urn:not-on-this-server")])
        XCTAssertEqual(service.plan.count, 2)
        let first = try XCTUnwrap(service.plan.first)
        XCTAssertEqual(first.publishingInterval, 200)
        XCTAssertEqual(first.priority, 3)
        XCTAssertEqual(first.items.map(\.samplingInterval), [150, 500], "Requested values are kept")
        XCTAssertEqual(first.items.first?.queueSize, 4)
        XCTAssertEqual(first.items.first?.discardOldest, false)
        XCTAssertEqual(first.items.last?.mode, .disabled)
        XCTAssertEqual(service.plan.last?.publishingEnabled, false)
        XCTAssertEqual(service.defaultSubscriptionId, service.plan.last?.liveId)
        XCTAssertTrue(service.isLogged(OPCUANodeId(numericId: 2267)))

        // The snapshot gives the same workspace back (minus what failed).
        let snapshot = service.workspaceSnapshot(connection: workspace().connection, eventMonitor: nil)
        XCTAssertEqual(snapshot.subscriptions.map { $0.items.map(\.displayName) },
                       [["CurrentTime", "ServiceLevel"], ["CurrentTime slow"]])
        XCTAssertEqual(snapshot.subscriptions.first?.items.last?.monitoringMode, .disabled)
        XCTAssertEqual(snapshot.defaultSubscriptionIndex, 1)
        XCTAssertEqual(snapshot.loggedNodes, ["i=2267"])
        XCTAssertFalse(snapshot.namespaceUris.isEmpty)
        let decoded = try XCTUnwrap(WorkspaceDocument.decode(try WorkspaceDocument(servers: [snapshot]).encoded()).servers.first)
        XCTAssertEqual(decoded.savedAt.timeIntervalSince1970, snapshot.savedAt.timeIntervalSince1970, accuracy: 0.001,
                       "Saved with milliseconds")
        var expected = snapshot
        expected.savedAt = decoded.savedAt
        XCTAssertEqual(decoded, expected)

        // Applied again: everything is there already.
        let again = await service.applyWorkspace(WorkspaceApplyPlan.make(
            from: snapshot, namespaces: service.namespaceArray,
            alreadyMonitored: Set(service.subscriptions.flatMap(\.monitoredItems).map { $0.nodeId.toString() }),
            keepsEmptySubscriptions: false))
        XCTAssertEqual(again.created, 0)
        XCTAssertEqual(again.skipped, 3)
        XCTAssertEqual(service.plan.count, 2, "No empty duplicates")
    }

    func test_applier_restoresEventMonitorOnAViewModel() async throws {
        let viewModel = TestEnvironment.mainViewModel(defaults)
        viewModel.opcuaService.persistToDatabase = false
        viewModel.serverUrl = url
        viewModel.configuration = Self.noSecurity
        services.append(viewModel.opcuaService)
        await viewModel.connect()
        XCTAssertTrue(viewModel.isConnected)

        var server = workspace()
        server.eventMonitor = WorkspaceEventMonitor(
            notifier: "i=2253", notifierName: "Server", eventType: "i=2041", eventTypeName: "BaseEventType",
            fields: Array(EventFieldKey.defaults), severityFilterEnabled: true, severityOperator: 4,
            severityThreshold: "100")
        let report = await WorkspaceApplier.apply(server, to: viewModel)
        XCTAssertTrue(report.eventMonitorRestored)
        let config = try XCTUnwrap(viewModel.subscriptionViewModel.eventMonitor?.config)
        XCTAssertTrue(config.severityFilterEnabled)
        XCTAssertEqual(config.severityThreshold, "100")

        let snapshot = WorkspaceApplier.snapshot(of: viewModel)
        XCTAssertEqual(snapshot.eventMonitor?.severityThreshold, "100")
        XCTAssertEqual(snapshot.connection.securityMode, WorkspaceConnection.SecurityMode.none)
        XCTAssertEqual(snapshot.monitoredItemCount, 3)
    }

    func test_store_savesOnDisconnect_andOffersAfterTheNextConnect() async throws {
        let store = WorkspaceStore(directory: directory, defaults: defaults)
        let pool = TestEnvironment.pool(defaults)
        let navigation = TestEnvironment.navigationState(defaults)
        store.attach(pool: pool, navigationState: navigation)
        let viewModel = pool.activeViewModel
        viewModel.opcuaService.persistToDatabase = false
        services.append(viewModel.opcuaService)
        viewModel.serverUrl = url
        viewModel.configuration = Self.noSecurity

        await viewModel.connect()
        XCTAssertTrue(viewModel.isConnected)
        let key = ConnectionProfile.normalizedURL(url)
        // Nothing saved yet: no offer; the user's items get saved.
        let subscription = try await viewModel.opcuaService.createSubscription(publishingInterval: 250)
        _ = try await viewModel.opcuaService.createMonitoredItems(
            [MonitoredItemRequest(nodeId: OPCUANodeId(numericId: 2258), displayName: "CurrentTime", samplingInterval: 250,
                                  queueSize: 2),
             MonitoredItemRequest(nodeId: OPCUANodeId(numericId: 2267), displayName: "ServiceLevel")],
            subscriptionId: subscription)
        try await waitUntil { store.savedWorkspace(for: key)?.monitoredItemCount == 2 }

        // Disconnect empties the plan, but never the saved workspace.
        await viewModel.disconnect()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(store.savedWorkspace(for: key)?.monitoredItemCount, 2)
        XCTAssertTrue(store.offers.isEmpty)

        // Next connect: offered, not restored on its own.
        await viewModel.connect()
        try await waitUntil { store.offers[pool.activeID] != nil }
        XCTAssertEqual(store.offers[pool.activeID]?.itemCount, 2)
        XCTAssertTrue(viewModel.opcuaService.plan.isEmpty)

        store.acceptOffer(pool.activeID)
        try await waitUntil { viewModel.monitoredItemCount == 2 }
        XCTAssertEqual(viewModel.opcuaService.plan.first?.items.first?.queueSize, 2)
        XCTAssertNil(store.offers[pool.activeID])

        // With "Restore automatically" the next connect restores at once.
        await viewModel.disconnect()
        defaults.set(true, forKey: WorkspaceStore.autoRestoreKey)
        await viewModel.connect()
        try await waitUntil { viewModel.monitoredItemCount == 2 }
        XCTAssertTrue(store.offers.isEmpty)
        await viewModel.disconnect()
    }

    func test_compare_resolvesTheBrowsePathOnAnotherConnection() async throws {
        let first = TestEnvironment.service(defaults)
        let second = TestEnvironment.service(defaults)
        for service in [first, second] {
            service.persistToDatabase = false
            services.append(service)
            try await service.connect(to: url, configuration: Self.noSecurity)
        }
        let currentTime = OPCUANodeId(numericId: 2258)
        let path = try await CrossServerPathResolver.browsePath(of: currentTime, on: first)
        XCTAssertEqual(path.start, .objects)
        XCTAssertEqual(path.segments.map(\.name), ["Server", "ServerStatus", "CurrentTime"])
        XCTAssertEqual(path.text, "/Server/ServerStatus/CurrentTime")

        let match = await CrossServerPathResolver.resolve(path, sourceNode: currentTime,
                                                          sourceNamespaces: first.namespaceArray, on: second)
        let (node, how) = try match.get()
        XCTAssertEqual(node, currentTime)
        XCTAssertEqual(how, .browsePath)

        // Without a path the same NodeId is the fallback; an unknown one is not found.
        let fallback = try await CrossServerPathResolver.resolve(nil, sourceNode: currentTime,
                                                                 sourceNamespaces: first.namespaceArray, on: second).get()
        XCTAssertEqual(fallback.1, .sameNodeId)
        let missing = await CrossServerPathResolver.resolve(nil, sourceNode: OPCUANodeId(namespaceIndex: 1, stringId: "Nope"),
                                                            sourceNamespaces: first.namespaceArray, on: second)
        XCTAssertThrowsError(try missing.get())
    }

    func test_compare_qualifiedNamesFollowNamespaceUris() {
        XCTAssertEqual(CrossServerPathResolver.qualifiedName(from: "3:Pump"), OPCUAQualifiedName(namespaceIndex: 3, name: "Pump"))
        XCTAssertEqual(CrossServerPathResolver.qualifiedName(from: "Server"), OPCUAQualifiedName(name: "Server"))
        XCTAssertEqual(CrossServerPathResolver.qualifiedName(from: "x:y"), OPCUAQualifiedName(name: "x:y"))
        let segments = [CrossServerPathResolver.Segment(namespaceUri: "http://opcfoundation.org/UA/", name: "Objects"),
                        CrossServerPathResolver.Segment(namespaceUri: "urn:line", name: "Pump")]
        XCTAssertEqual(CrossServerPathResolver.qualifiedNames(segments, namespaces: ["http://opcfoundation.org/UA/", "urn:a", "urn:line"]),
                       [OPCUAQualifiedName(name: "Objects"), OPCUAQualifiedName(namespaceIndex: 2, name: "Pump")])
        XCTAssertNil(CrossServerPathResolver.qualifiedNames(segments, namespaces: ["http://opcfoundation.org/UA/"]))
    }

    func test_store_resolvesNamespacesOnlyAfterTheConnectHasFinished() async throws {
        defaults.set(true, forKey: WorkspaceStore.autoRestoreKey)
        let store = WorkspaceStore(directory: directory, defaults: defaults)
        let pool = TestEnvironment.pool(defaults)
        store.attach(pool: pool, navigationState: TestEnvironment.navigationState(defaults))
        let viewModel = pool.activeViewModel
        viewModel.opcuaService.persistToDatabase = false
        services.append(viewModel.opcuaService)
        viewModel.serverUrl = url
        viewModel.configuration = Self.noSecurity
        let uri = try XCTUnwrap(server.namespaceArray.dropFirst().first, "ns=1 of the simulation server")
        let pumpText = "nsu=\(uri);s=Pump"

        // Automatic restore of an item in ns=1.
        store.saveAutomatic(WorkspaceServer(
            connection: WorkspaceConnection(url: url, securityMode: WorkspaceConnection.SecurityMode.none),
            subscriptions: [WorkspaceSubscription(publishingInterval: 250, items: [
                WorkspaceItem(nodeId: pumpText, displayName: "Pump", samplingInterval: 250, queueSize: 1),
            ])]))
        await viewModel.connect()
        try await waitUntil { viewModel.monitoredItemCount == 1 }
        XCTAssertEqual(viewModel.opcuaService.plan.first?.items.first?.nodeId, OPCUANodeId(namespaceIndex: 1, stringId: "Pump"))
        await viewModel.disconnect()

        // A pending apply (last session) of another ns=1 workspace.
        defaults.set(false, forKey: WorkspaceStore.autoRestoreKey)
        defaults.set(true, forKey: WorkspaceStore.restoreSessionAtLaunchKey)
        let session = WorkspaceServer(
            connection: WorkspaceConnection(url: url, securityMode: WorkspaceConnection.SecurityMode.none),
            subscriptions: [WorkspaceSubscription(publishingInterval: 500, items: [
                WorkspaceItem(nodeId: pumpText, displayName: "Pump", samplingInterval: 500, queueSize: 1),
                WorkspaceItem(nodeId: "i=2258", displayName: "CurrentTime", samplingInterval: 500, queueSize: 1),
            ])])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try WorkspaceDocument(servers: [session]).encoded().write(to: store.lastSessionURL)
        store.restoreLastSessionIfEnabled()
        await viewModel.connect()
        try await waitUntil { viewModel.monitoredItemCount == 2 }
        XCTAssertTrue(store.pendingApplies.isEmpty)
        XCTAssertTrue(store.offers.isEmpty, "The pending workspace replaces the offer")
        await viewModel.disconnect()
    }

    func test_store_manualReconnectContinuesTheSession() async throws {
        let store = WorkspaceStore(directory: directory, defaults: defaults)
        let pool = TestEnvironment.pool(defaults)
        store.attach(pool: pool, navigationState: TestEnvironment.navigationState(defaults))
        let viewModel = pool.activeViewModel
        let service = viewModel.opcuaService
        service.persistToDatabase = false
        services.append(service)
        viewModel.serverUrl = url
        viewModel.configuration = Self.noSecurity
        let key = ConnectionProfile.normalizedURL(url)
        store.saveAutomatic(workspace())

        // Offer dismissed, then a manual reconnect: not offered again.
        await viewModel.connect()
        try await waitUntil { store.offers[pool.activeID] != nil }
        store.dismissOffer(pool.activeID)
        try await service.reconnectPreservingSubscriptions()
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertTrue(store.offers.isEmpty)

        // With "Restore automatically": restored once, a manual reconnect
        // brings the same items back without creating them twice.
        await viewModel.disconnect()
        store.saveAutomatic(workspace())
        defaults.set(true, forKey: WorkspaceStore.autoRestoreKey)
        await viewModel.connect()
        try await waitUntil { viewModel.monitoredItemCount == 3 }
        try await service.reconnectPreservingSubscriptions()
        try await waitUntil { !service.isRestoringSubscriptions && viewModel.monitoredItemCount == 3 }
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(viewModel.monitoredItemCount, 3)
        XCTAssertEqual(service.plan.count, 2)
        XCTAssertTrue(store.offers.isEmpty)
        // Autosave stays on after the reconnect.
        _ = try await service.createMonitoredItems(
            [MonitoredItemRequest(nodeId: OPCUANodeId(numericId: 2259), displayName: "State")],
            subscriptionId: try XCTUnwrap(service.plan.first?.liveId))
        try await waitUntil { store.savedWorkspace(for: key)?.monitoredItemCount == 4 }
        await viewModel.disconnect()
    }

    func test_store_openOffer_savesItemsTheUserCreatesMeanwhile() async throws {
        let store = WorkspaceStore(directory: directory, defaults: defaults)
        let pool = TestEnvironment.pool(defaults)
        store.attach(pool: pool, navigationState: TestEnvironment.navigationState(defaults))
        let viewModel = pool.activeViewModel
        let service = viewModel.opcuaService
        service.persistToDatabase = false
        services.append(service)
        viewModel.serverUrl = url
        viewModel.configuration = Self.noSecurity
        let key = ConnectionProfile.normalizedURL(url)
        store.saveAutomatic(workspace())

        await viewModel.connect()
        try await waitUntil { store.offers[pool.activeID] != nil }
        // The banner is ignored; the user builds a new item by hand.
        let subscription = try await service.createSubscription(publishingInterval: 250)
        _ = try await service.createMonitoredItems(
            [MonitoredItemRequest(nodeId: OPCUANodeId(numericId: 2259), displayName: "State")],
            subscriptionId: subscription)
        // The file keeps the offered items and takes the new one.
        try await waitUntil { store.savedWorkspace(for: key)?.monitoredItemCount == 5 }
        XCTAssertNotNil(store.offers[pool.activeID], "The offer stays")

        // Accepting still restores what was offered.
        store.acceptOffer(pool.activeID)
        try await waitUntil { viewModel.monitoredItemCount == 4 }
        try await waitUntil { store.savedWorkspace(for: key)?.monitoredItemCount == 4 }
        await viewModel.disconnect()
    }

    func test_store_openOffer_survivesDisconnectWithTheUsersNewItems() async throws {
        let store = WorkspaceStore(directory: directory, defaults: defaults)
        let pool = TestEnvironment.pool(defaults)
        store.attach(pool: pool, navigationState: TestEnvironment.navigationState(defaults))
        let viewModel = pool.activeViewModel
        let service = viewModel.opcuaService
        service.persistToDatabase = false
        services.append(service)
        viewModel.serverUrl = url
        viewModel.configuration = Self.noSecurity
        let key = ConnectionProfile.normalizedURL(url)
        store.saveAutomatic(workspace())

        await viewModel.connect()
        try await waitUntil { store.offers[pool.activeID] != nil }
        let subscription = try await service.createSubscription(publishingInterval: 250)
        _ = try await service.createMonitoredItems(
            [MonitoredItemRequest(nodeId: OPCUANodeId(numericId: 2259), displayName: "State"),
             // Offered already: kept once.
             MonitoredItemRequest(nodeId: OPCUANodeId(numericId: 2258), displayName: "CurrentTime")],
            subscriptionId: subscription)
        try await waitUntil { store.savedWorkspace(for: key)?.monitoredItemCount == 5 }

        // The offer is never answered.
        await viewModel.disconnect()
        let saved = try XCTUnwrap(store.savedWorkspace(for: key))
        XCTAssertEqual(saved.monitoredItemCount, 5, "Offered items and the new one survive the disconnect")
        XCTAssertEqual(Array(saved.subscriptions.prefix(2)), workspace().subscriptions, "The offered workspace comes first")

        // The next connect offers all of them.
        await viewModel.connect()
        try await waitUntil { store.offers[pool.activeID] != nil }
        XCTAssertEqual(store.offers[pool.activeID]?.itemCount, 5)
        await viewModel.disconnect()
    }

    func test_merging_appendsOnlyNewNodes() {
        let offered = workspace()
        var current = WorkspaceServer(connection: offered.connection)
        current.subscriptions = [WorkspaceSubscription(publishingInterval: 250, items: [
            WorkspaceItem(nodeId: "i=2258", displayName: "Duplicate", samplingInterval: 250, queueSize: 1),
            WorkspaceItem(nodeId: "i=2259", displayName: "State", samplingInterval: 250, queueSize: 1),
        ])]
        current.loggedNodes = ["i=2267", "i=2259"]
        let merged = WorkspaceStore.merging(offered, with: current)
        XCTAssertEqual(merged.monitoredItemCount, offered.monitoredItemCount + 1)
        XCTAssertEqual(merged.subscriptions.last?.items.map(\.nodeId), ["i=2259"])
        XCTAssertEqual(merged.loggedNodes, ["i=2267", "i=2259"])
        XCTAssertEqual(merged.defaultSubscriptionIndex, offered.defaultSubscriptionIndex)
        // Nothing new: the offered workspace unchanged.
        let unchanged = WorkspaceStore.merging(offered, with: WorkspaceServer(connection: offered.connection))
        XCTAssertEqual(unchanged.subscriptions, offered.subscriptions)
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
