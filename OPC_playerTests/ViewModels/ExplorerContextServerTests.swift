//
//  ExplorerContextServerTests.swift
//  OPC_playerTests
//
//  The per-connection explorer context against the in-process simulation
//  server: first scan with an open window, call history per server, batched
//  change logging, read-only mirrors and the program state watch
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Combine
import XCTest
import Darwin
import Observation
@testable import OPC_player

@MainActor
final class ExplorerContextServerTests: XCTestCase {
    private var server: OPCUASimulationServer!
    private var viewModel: MainViewModel!
    private var context: ExplorerConnectionContext?
    private var port: UInt16 = 0
    private var cancellables = Set<AnyCancellable>()

    override func setUp() async throws {
        try await super.setUp()
        server = OPCUASimulationServer()
        for index in 1...5 { try addVariable("Setpoint\(index)", dataType: 11) }
        port = try Self.freePort()
        try server.start(onPort: port)
        viewModel = TestEnvironment.mainViewModel()
        viewModel.opcuaService.persistToDatabase = false
        var config = OPCUAClientConfiguration()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        try await viewModel.opcuaService.connect(to: "opc.tcp://localhost:\(port)", configuration: config)
        for _ in 0..<500 where !viewModel.isConnected {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(viewModel.isConnected)
    }

    override func tearDown() async throws {
        cancellables.removeAll()
        context?.close()
        context = nil
        await viewModel?.opcuaService.disconnect()
        viewModel = nil
        server?.stop()
        server = nil
        try await super.tearDown()
    }

    private func addVariable(_ name: String, dataType: UInt32) throws {
        let descriptor = OPCServerNodeDescriptor()
        descriptor.nodeId = OPCNodeId(namespace: 1, stringId: name)
        descriptor.browseName = name
        descriptor.displayName = name
        descriptor.nodeClass = .variable
        descriptor.parentNodeId = OPCNodeId.objectsFolder()
        descriptor.referenceToParent = OPCNodeId(namespace: 0, numericId: 35)
        descriptor.typeDefinition = OPCNodeId(namespace: 0, numericId: 63)
        descriptor.dataType = OPCNodeId(namespace: 0, numericId: dataType)
        descriptor.valueRank = -1
        descriptor.accessLevel = 3
        try server.addNode(descriptor)
    }

    private func makeContext() -> ExplorerConnectionContext {
        let context = ExplorerConnectionContext(connectionId: UUID(), viewModel: viewModel)
        self.context = context
        return context
    }

    private func wait(timeout: Duration = .seconds(15), until condition: () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition(), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The first scan resets the models (no endpoint scanned yet); an open
    /// window must keep loading data types and access levels afterwards.
    func test_firstSync_withOpenWindow_loadsDetails() async {
        let context = makeContext()
        context.windowOpened(.dataPoints)
        context.dataPoints.windowDidAppear()
        context.sync(for: .dataPoints)

        XCTAssertTrue(context.crawler.hasStarted)
        XCTAssertFalse(context.dataPoints.isSuspended, "a new scan must not pause the open window")

        await wait { !context.crawler.isRunning }
        XCTAssertFalse(context.crawler.isRunning, "crawl did not finish")
        // The view forwards item changes; here the test does.
        context.dataPoints.itemsDidChange(finished: true)
        await wait { !context.dataPoints.details.isEmpty && context.dataPoints.pendingDetailCount == 0 }

        XCTAssertGreaterThan(context.dataPoints.variableCount, 0)
        XCTAssertFalse(context.dataPoints.details.isEmpty, "the detail loader never ran")
        let setpoint = OPCUANodeId(namespaceIndex: 1, stringId: "Setpoint1").toString()
        XCTAssertEqual(context.dataPoints.details[setpoint]?.dataTypeId, "i=11")
        XCTAssertNil(context.dataPoints.detailLoadError)
    }

    func test_sync_sameServer_keepsCallHistory_newNamespaceTable_replacesIt() {
        let context = makeContext()
        context.sync(for: .methods)
        let session = context.callSession
        context.sync(for: .methods)
        XCTAssertTrue(context.callSession === session, "a resync of the same server keeps the history")

        // Same URL, another server (a replaced PLC): the table differs.
        let table = viewModel.namespaceArray
        XCTAssertFalse(table.isEmpty)
        viewModel.namespaceArray = table + ["urn:replaced:plc"]
        context.sync(for: .methods)
        XCTAssertFalse(context.callSession === session, "history must not replay method ids on another server")
        context.stopScan()
    }

    func test_stopLogging_ofASelection_changesTheMarksOnce() {
        let context = makeContext()
        let service = viewModel.opcuaService
        let nodes = (1...5).map { OPCUANodeId(namespaceIndex: 1, stringId: "Setpoint\($0)") }
        service.setLogging(true, for: nodes)
        // The window feeds the mirror from $loggedNodeIds; here the test does.
        context.dataPoints.updateLoggedIds(service.loggedNodeIds)
        XCTAssertEqual(context.dataPoints.loggedIds.count, 5)

        var publishes = 0
        service.$loggedNodeIds.dropFirst().sink { _ in publishes += 1 }.store(in: &cancellables)
        context.dataPoints.startLogging(false, for: Set(nodes.map { $0.toString() }))

        XCTAssertTrue(service.loggedNodeIds.isEmpty)
        XCTAssertEqual(publishes, 1, "one batch call, not one per node")
        service.flushLoggedNodesSave()
    }

    func test_readOnly_reachesTheModelAndTheWriteSheetSource() {
        let context = makeContext()
        XCTAssertFalse(context.dataPoints.isReadOnly)
        XCTAssertFalse(context.dataPoints.valuesAreStale, "connected: values are live")
        viewModel.isReadOnly = true
        XCTAssertTrue(context.dataPoints.isReadOnly)
        XCTAssertTrue(ServiceNodeWriteSource(service: viewModel.opcuaService).isReadOnly)
        viewModel.isReadOnly = false
        XCTAssertFalse(ServiceNodeWriteSource(service: viewModel.opcuaService).isReadOnly)
    }

    /// An open write sheet follows a switch of read-only (observable source).
    func test_writeSheetSource_followsReadOnlySwitch() {
        let source = ServiceNodeWriteSource(service: viewModel.opcuaService)
        XCTAssertFalse(source.isReadOnly)
        let changed = SourceChangeFlag()
        withObservationTracking { _ = source.isReadOnly } onChange: { changed.set() }
        viewModel.isReadOnly = true
        XCTAssertTrue(source.isReadOnly)
        XCTAssertTrue(changed.isSet, "the sheet re-renders")
        viewModel.isReadOnly = false
        XCTAssertFalse(source.isReadOnly)
    }

    /// Changes faster than any polling interval all arrive as transitions,
    /// and closing the view (cancelling the task) ends the watch.
    func test_programWatch_listsEveryChange_andEndsWithTheTask() async throws {
        let service = viewModel.opcuaService
        await service.hiddenMonitoringReady()
        let model = MethodExplorerModel()
        model.attach(service: service)
        let state = OPCUANodeId(namespaceIndex: 1, stringId: "Setpoint1")
        let transition = OPCUANodeId(namespaceIndex: 1, stringId: "Setpoint2")
        let object = AddressSpaceCrawler.Item(nodeId: .objects, displayName: "Program", browseName: "Program",
                                              nodeClass: .object, typeDefinition: nil, parentId: .objects,
                                              path: ["Objects"])
        let program = MethodExplorerModel.Program(object: object, methods: [], currentStateId: state,
                                                  lastTransitionId: transition)
        let watchesBefore = service.watchCount
        let task = Task { await model.monitorProgramState(program, service: service) }
        await wait { service.watchCount == watchesBefore + 1 }
        XCTAssertEqual(service.watchCount, watchesBefore + 1, "the watch never started")
        XCTAssertTrue(model.programStates[program.id]?.hasBaseline == true)
        // The watch counts before its items exist: a value that only the
        // watch can deliver shows they do.
        try writeDoubles([5], to: "Setpoint1")
        await wait { model.programStates[program.id]?.currentState?.hasPrefix("5") == true }
        XCTAssertTrue(model.programStates[program.id]?.currentState?.hasPrefix("5") == true, "the watch delivers nothing")

        try writeDoubles([1, 2, 3], to: "Setpoint2")
        try writeDoubles([7], to: "Setpoint1")
        await wait { (model.programStates[program.id]?.recentTransitions.count ?? 0) >= 3 }
        let names = model.programStates[program.id]?.recentTransitions.map(\.name) ?? []
        XCTAssertEqual(names.count, 3, "\(names)")
        XCTAssertTrue(names.first?.hasPrefix("3") == true, "newest first: \(names)")
        await wait { model.programStates[program.id]?.currentState?.hasPrefix("7") == true }
        XCTAssertTrue(model.programStates[program.id]?.currentState?.hasPrefix("7") == true)

        task.cancel()
        await task.value
        await wait { service.watchCount == watchesBefore }
        XCTAssertEqual(service.watchCount, watchesBefore, "closing the view cancels the watch")
    }

    private func writeDoubles(_ values: [Double], to name: String) throws {
        let client = OPCUAClient()
        defer { client.disconnect() }
        try client.connect(toEndpoint: "opc.tcp://localhost:\(port)")
        for value in values {
            try client.writeValue(OPCVariant(double: value), toNode: OPCNodeId(namespace: 1, stringId: name))
        }
    }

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

/// Set from an observation `onChange` (any thread).
private final class SourceChangeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
