//
//  ConnectionDialogFlowTests.swift
//  OPC_playerTests
//
//  The connection view model steps the 2.0 dialog uses, against the
//  in-process simulation server: failure status and diagnostics of a
//  connect, a reconnect with changed settings that keeps the subscriptions,
//  a reverse connect, the browser reset on a new session, and the
//  dialog's decisions (read-only timing, same session, Retry Now).
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class ConnectionDialogFlowTests: XCTestCase {

    private var server: OPCUASimulationServer!
    private var serverPort: UInt16 = 0
    private var models: [MainViewModel] = []

    private var forwardURL: String { "opc.tcp://localhost:\(serverPort)" }

    override func setUp() async throws {
        try await super.setUp()
        server = OPCUASimulationServer()
        serverPort = try CoreAPITests.freePort()
    }

    override func tearDown() async throws {
        for model in models { await model.opcuaService.disconnect() }
        models = []
        server?.stop()
        server = nil
        try await super.tearDown()
    }

    func test_connectFailure_keepsTheServiceStatusAndLog() async throws {
        let main = makeModel()
        main.serverUrl = "opc.tcp://127.0.0.1:\(try CoreAPITests.freePort())"
        main.connectionViewModel.postsConnectFailureToast = false
        await main.connect()

        let connection = main.connectionViewModel
        XCTAssertFalse(main.isConnected)
        XCTAssertNotNil(connection.lastConnectFailure)
        XCTAssertNotNil(connection.lastConnectFailureStatus, "The status comes from the service, not from the text")
        XCTAssertEqual(connection.lastConnectFailureStatus?.code, main.opcuaService.lastConnectStatus?.code)
        XCTAssertEqual(connection.lastConnectFailureDiagnostics, main.opcuaService.lastConnectDiagnostics)
    }

    func test_reconnectWithChangedSettings_keepsTheSubscriptions() async throws {
        try server.start(onPort: serverPort)
        let main = makeModel()
        main.serverUrl = forwardURL
        main.configuration = Self.noneConfiguration
        await main.connect()
        XCTAssertTrue(main.isConnected)
        await main.createSubscription(publishingInterval: 500)
        try await waitUntil { main.subscriptions.count == 1 }

        var changed = Self.noneConfiguration
        changed.sessionTimeout = 120_000
        main.configuration = changed
        await main.connectionViewModel.reconnect(configuration: changed)

        XCTAssertTrue(main.isConnected)
        XCTAssertNil(main.connectionViewModel.lastConnectFailure)
        try await waitUntil { main.subscriptions.count == 1 && !main.opcuaService.isRestoringSubscriptions }
        XCTAssertFalse(main.rootNodes.isEmpty, "The browser is loaded again for the new session")
    }

    func test_connectReverse_takesTheServerUrlTheServerReports() async throws {
        try server.start(onPort: serverPort)
        let main = makeModel()
        main.serverUrl = ""
        main.configuration = Self.noneConfiguration
        main.connectionViewModel.postsConnectFailureToast = false
        let listenPort = try CoreAPITests.freePort()
        let parameters = OPCUAService.ReverseConnectParameters(port: listenPort, listenHosts: ["127.0.0.1"],
                                                                timeout: .seconds(10))
        let connecting = Task { await main.connectionViewModel.connectReverse(parameters) }
        try await Task.sleep(for: .milliseconds(300))
        let handle = try server.addReverseConnect(to: "opc.tcp://127.0.0.1:\(listenPort)")
        defer { server.removeReverseConnect(handle) }
        await connecting.value

        XCTAssertTrue(main.isConnected, main.connectionViewModel.lastConnectFailure ?? "")
        XCTAssertEqual(main.opcuaService.reverseParameters, parameters)
        XCTAssertFalse(main.serverUrl.isEmpty)
        XCTAssertEqual(main.serverUrl, main.opcuaService.endpointUrl)
    }

    func test_cancelledReverseConnect_isNoFailure() async throws {
        let main = makeModel()
        main.configuration = Self.noneConfiguration
        main.connectionViewModel.postsConnectFailureToast = false
        let parameters = OPCUAService.ReverseConnectParameters(port: try CoreAPITests.freePort(),
                                                                listenHosts: ["127.0.0.1"], timeout: .seconds(30))
        let started = ContinuousClock.now
        let connecting = Task { await main.connectionViewModel.connectReverse(parameters) }
        try await Task.sleep(for: .milliseconds(300))
        connecting.cancel()
        await connecting.value

        XCTAssertLessThan(ContinuousClock.now - started, .seconds(10), "Cancelling ends the wait at once")
        XCTAssertFalse(main.isConnected)
        XCTAssertNil(main.connectionViewModel.lastConnectFailure)
    }

    func test_clearBrowseState_resetsTheBrowserSession() {
        let main = makeModel()
        let generation = main.browseVM.sessionGeneration
        main.rootNodes = [TestNodeFactory.makeBrowseTreeNode()]
        main.connectionViewModel.clearBrowseState()
        XCTAssertGreaterThan(main.browseVM.sessionGeneration, generation, "Running browse jobs are dropped")
        XCTAssertTrue(main.rootNodes.isEmpty)
    }

    // Read-only timing, reverse "same session", Retry Now, disconnect during a reverse wait

    func test_readOnly_isSwitchedOnBeforeTheSessionChangeButOffOnlyAfterTheConnect() {
        typealias VM = ConnectionViewModel
        // A Replace with a writable profile keeps a read-only session protected until the new one is up.
        XCTAssertTrue(VM.readOnlyToApply(live: true, draft: false, moment: .changingSession))
        XCTAssertFalse(VM.readOnlyToApply(live: true, draft: false, moment: .connected))
        // Switching it on never waits.
        XCTAssertTrue(VM.readOnlyToApply(live: false, draft: true, moment: .changingSession))
        XCTAssertTrue(VM.readOnlyToApply(live: false, draft: true, moment: .connected))
        XCTAssertFalse(VM.readOnlyToApply(live: false, draft: false, moment: .changingSession))
    }

    func test_reverseWithChangedWait_isAnotherSession() {
        let config = Self.noneConfiguration
        var draft = Self.draft(for: config)
        draft.reverse = ConnectionViewModel.ReverseSettings(port: 4844, expectedServerUri: "urn:plc",
                                                            timeoutSeconds: 60, securityMode: .none)
        let live = draft.reverse?.parameters
        XCTAssertTrue(ConnectionViewModel.isSameLiveServer(isConnected: true, liveUrl: "opc.tcp://plc:4840",
                                                           liveReverse: live, draft: draft))

        var changedWait = draft
        changedWait.reverse?.timeoutSeconds = 120
        XCTAssertFalse(ConnectionViewModel.targetsSameServer(liveUrl: "", liveReverse: live, draft: changedWait),
                       "A changed wait can't be applied by the reconnect that keeps the subscriptions")
        var changedUri = draft
        changedUri.reverse?.expectedServerUri = "urn:other"
        XCTAssertFalse(ConnectionViewModel.isSameLiveServer(isConnected: true, liveUrl: "", liveReverse: live,
                                                            draft: changedUri))
        XCTAssertFalse(ConnectionViewModel.shouldRetryReconnect(isConnected: false, waiting: true, liveUrl: "",
                                                                liveReverse: live, config: config,
                                                                draft: changedWait, password: ""))
    }

    func test_retryNow_onlyWithTheSameLogin() {
        var config = Self.noneConfiguration
        config.authType = .userPassword
        config.username = "operator"
        config.password = "secret"
        var draft = Self.draft(for: config)
        draft.url = "opc.tcp://plc:4840"
        let url = "opc.tcp://PLC:4840/"
        XCTAssertTrue(ConnectionViewModel.shouldRetryReconnect(isConnected: false, waiting: true, liveUrl: url,
                                                               liveReverse: nil, config: config, draft: draft,
                                                               password: "secret"))
        XCTAssertFalse(ConnectionViewModel.shouldRetryReconnect(isConnected: false, waiting: true, liveUrl: url,
                                                                liveReverse: nil, config: config, draft: draft,
                                                                password: "changed"))
        var slower = draft
        slower.connectTimeout += 1000
        XCTAssertFalse(ConnectionViewModel.shouldRetryReconnect(isConnected: false, waiting: true, liveUrl: url,
                                                                liveReverse: nil, config: config, draft: slower,
                                                                password: "secret"))
    }

    func test_disconnect_endsAReverseWait() async throws {
        try server.start(onPort: serverPort)
        let main = makeModel()
        main.configuration = Self.noneConfiguration
        main.connectionViewModel.postsConnectFailureToast = false
        let listenPort = try CoreAPITests.freePort()
        let parameters = OPCUAService.ReverseConnectParameters(port: listenPort, listenHosts: ["127.0.0.1"],
                                                                timeout: .seconds(30))
        let started = ContinuousClock.now
        let connecting = Task { await main.connectionViewModel.connectReverse(parameters) }
        try await Task.sleep(for: .milliseconds(300))
        await main.disconnect()
        await connecting.value
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(10), "The disconnect ends the wait at once")

        // A server dialling in afterwards finds nobody listening.
        let handle = try server.addReverseConnect(to: "opc.tcp://127.0.0.1:\(listenPort)")
        defer { server.removeReverseConnect(handle) }
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(main.isConnected)
        XCTAssertFalse(main.opcuaService.hasClient)
        XCTAssertNil(main.connectionViewModel.lastConnectFailure, "A disconnect is no failure")
    }

    // Helpers

    private static func draft(for config: OPCUAClientConfiguration) -> ConnectionViewModel.ConnectionDraft {
        ConnectionViewModel.ConnectionDraft(
            url: "", authType: config.authType, username: config.username, rememberPassword: false,
            certificatePath: "", privateKeyPath: "", connectTimeout: config.connectTimeout,
            sessionTimeout: config.sessionTimeout, profileID: nil)
    }

    private static var noneConfiguration: OPCUAClientConfiguration {
        var config = OPCUAClientConfiguration()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        return config
    }

    private func makeModel() -> MainViewModel {
        let main = TestEnvironment.mainViewModel()
        main.opcuaService.persistToDatabase = false
        models.append(main)
        return main
    }

    private func waitUntil(timeout: Duration = .seconds(15), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Condition not met in time") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
