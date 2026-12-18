//
//  ConnectionLifecycleTests.swift
//  OPC_playerTests
//
//  Lifecycle-owned reverse connect and
//  reconnect, observable mirrors (shutdown, address space), Open Recent with
//  profile id and unattended connect rules, strict certificate trust, and
//  small UI decisions (notification window, chart axis, explorer notice,
//  event notifier, read-only method list).
//  Author: Lucas Abdulwahed
//

import Darwin
import XCTest
@testable import OPC_player

@MainActor
final class ConnectionLifecycleTests: XCTestCase {

    private var server: OPCUASimulationServer?
    private var models: [MainViewModel] = []
    /// What the models, pools and navigation states write (recording choice,
    /// last tab, recent servers) goes to a suite of this test, never to the
    /// user's settings.
    private lazy var defaults: UserDefaults = isolatedDefaults()

    override func tearDown() async throws {
        for model in models { await model.opcuaService.disconnect() }
        models = []
        server?.stop()
        server = nil
        try await super.tearDown()
    }

    // Lifecycle-owned reverse connect and reconnect

    func test_connect_cancelsAReverseWaitOfTheSameConnection() async throws {
        let url = try startServer()
        let main = makeModel()
        let parameters = OPCUAService.ReverseConnectParameters(port: try Self.freePort(), listenHosts: ["127.0.0.1"],
                                                                timeout: .seconds(30))
        let started = ContinuousClock.now
        let waiting = Task { await main.connectReverse(parameters) }
        try await Task.sleep(for: .milliseconds(300))
        await main.connect(to: url)
        await waiting.value

        XCTAssertLessThan(ContinuousClock.now - started, .seconds(15), "The connect ends the wait")
        XCTAssertTrue(main.isConnected, main.connectionViewModel.lastConnectFailure ?? "")
        XCTAssertNil(main.opcuaService.reverseParameters, "The direct connect won, not the reverse wait")
    }

    func test_cancellingTheCaller_stopsTheReverseWait() async throws {
        let main = makeModel()
        let parameters = OPCUAService.ReverseConnectParameters(port: try Self.freePort(), listenHosts: ["127.0.0.1"],
                                                                timeout: .seconds(30))
        let started = ContinuousClock.now
        let waiting = Task { await main.connectReverse(parameters) }
        try await Task.sleep(for: .milliseconds(300))
        waiting.cancel()
        await waiting.value
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(10))
        XCTAssertFalse(main.isConnected)
        XCTAssertNil(main.connectionViewModel.lastConnectFailure, "A cancelled wait is no failure")
    }

    func test_reconnect_clearsAStaleFailureAndKeepsSubscriptions() async throws {
        let url = try startServer()
        let main = makeModel()
        await main.connect(to: url)
        XCTAssertTrue(main.isConnected)
        await main.createSubscription(publishingInterval: 500)
        try await waitUntil { main.subscriptions.count == 1 }
        main.connectionViewModel.recordConnectFailure(OPCUAError.notConnected, url: url)
        XCTAssertNotNil(main.connectionViewModel.lastConnectFailure)

        await main.reconnect()
        XCTAssertTrue(main.isConnected)
        XCTAssertNil(main.connectionViewModel.lastConnectFailure)

        await main.reconnect(configuration: Self.noneConfiguration)
        XCTAssertTrue(main.isConnected)
        try await waitUntil { main.subscriptions.count == 1 && !main.opcuaService.isRestoringSubscriptions }
    }

    // Observable mirrors

    func test_serverShutdownAndAddressSpace_areMirrored() {
        let main = makeModel()
        XCTAssertNil(main.serverShutdown)
        main.opcuaService.applyServerStatus([OPCUANodeId(numericId: 2992): [value(.uint32(30), .uint32)]], now: .now)
        XCTAssertEqual(main.serverShutdown?.secondsTillShutdown, 30)

        let before = main.addressSpaceGeneration
        main.opcuaService.noteAddressSpaceChanged()
        XCTAssertEqual(main.addressSpaceGeneration, before + 1)
    }

    // Open Recent and unattended connect

    func test_openRecentServer_handsTheProfileAndAutoConnectToTheDialog() {
        let pool = TestEnvironment.pool(defaults)
        let navigation = TestEnvironment.navigationState(defaults)
        let id = UUID()
        pool.openRecentServer("opc.tcp://plc:4840", profileID: id, asAdditionalConnection: false,
                              navigationState: navigation, autoConnect: true)
        XCTAssertEqual(navigation.pendingConnectionURL, "opc.tcp://plc:4840")
        XCTAssertEqual(navigation.pendingConnectionProfileID, id)
        XCTAssertTrue(navigation.pendingAutoConnect)
        XCTAssertTrue(navigation.showConnectionSheet)

        navigation.openConnectionDialog(prefilledWith: "opc.tcp://other:4840")
        XCTAssertNil(navigation.pendingConnectionProfileID, "A plain open forgets an earlier pick")
        XCTAssertFalse(navigation.pendingAutoConnect)
    }

    // Saved credentials of removed servers

    func test_passwordCleanup_deletesUnsharedAndAsksForSharedPasswords() {
        let plc = ConnectionProfile(url: "opc.tcp://PLC:4840/", authType: .userPassword, username: "op", rememberPassword: true)
        let copy = ConnectionProfile(url: "opc.tcp://plc", authType: .userPassword, username: "op")
        let otherUser = ConnectionProfile(url: "opc.tcp://plc:4840", authType: .userPassword, username: "admin")
        let otherServer = ConnectionProfile(url: "opc.tcp://plc2:4840", authType: .userPassword, username: "op")
        let anonymous = ConnectionProfile(url: "opc.tcp://plc:4840", authType: .anonymous)
        let login = ConnectionActions.SavedLogin(key: ConnectionProfile.normalizedURL("opc.tcp://plc:4840"), username: "op")

        XCTAssertEqual(ConnectionActions.passwordCleanup(removing: plc, remaining: [otherUser, otherServer, anonymous]),
                       .delete(login))
        XCTAssertEqual(ConnectionActions.passwordCleanup(removing: plc, remaining: [copy, otherUser]),
                       .ask(login, sharedWith: [copy]), "Another entry of the same server and user still reads it")
        XCTAssertEqual(ConnectionActions.passwordCleanup(removing: anonymous, remaining: [plc]), .none)
        XCTAssertEqual(ConnectionActions.passwordCleanup(removing: plc, remaining: [plc]), .delete(login),
                       "The removed entry itself does not count")

        // Nobody remembers the password: nothing in the Keychain to ask about.
        let forgetting = ConnectionProfile(url: "opc.tcp://plc:4840", authType: .userPassword, username: "op")
        XCTAssertEqual(ConnectionActions.passwordCleanup(removing: forgetting, remaining: [copy]), .delete(login))
        var remembering = copy
        remembering.rememberPassword = true
        XCTAssertEqual(ConnectionActions.passwordCleanup(removing: forgetting, remaining: [remembering]),
                       .ask(login, sharedWith: [remembering]), "Another entry remembers it")
    }

    func test_deleteSavedCredentials_removesPasswordsUnderBothURLsAndCertificateFiles() async throws {
        let keychain = KeychainService(servicePrefix: "com.LucasAapps.iOPCPlayerTests.\(UUID().uuidString)")
        let url = "opc.tcp://PLC-\(UUID().uuidString.prefix(8)):4840/"
        let profile = ConnectionProfile(url: url, authType: .userPassword, username: "op")
        let key = profile.key
        let certificate = ConnectionProfile.certificateAccount(.certificate, url: url)
        let legacyKey = ConnectionProfile.legacyCertificateAccount(.privateKey, url: url)
        addTeardownBlock {
            try? keychain.deletePassword(for: key, username: "op")
            try? keychain.deletePassword(for: url, username: "op")
            try? keychain.deleteCertificatePath(for: certificate)
            try? keychain.deleteCertificatePath(for: legacyKey)
        }

        let left = try await Task.detached { () throws -> [Bool] in
            try keychain.savePassword("new", for: key, username: "op")
            try keychain.savePassword("legacy", for: url, username: "op")
            try keychain.saveCertificatePath("/tmp/missing-cert.pem", for: certificate)
            try keychain.saveCertificatePath("/tmp/missing-key.pem", for: legacyKey)

            // Passwords only: the certificate files stay while the server is listed.
            ConnectionActions.deleteSavedCredentials(of: [profile], certificateFiles: false, keychain: keychain)
            let afterPasswords = [try keychain.loadPassword(for: key, username: "op") != nil,
                                  try keychain.loadPassword(for: url, username: "op") != nil,
                                  try keychain.loadCertificatePath(for: certificate) != nil]
            ConnectionActions.deleteSavedCredentials(of: [profile], passwords: false, certificateFiles: true,
                                                     keychain: keychain)
            return afterPasswords + [try keychain.loadCertificatePath(for: certificate) != nil,
                                     try keychain.loadCertificatePath(for: legacyKey) != nil]
        }.value
        XCTAssertEqual(left, [false, false, true, false, false])
    }

    func test_clearRecentServers_forgetsTheProfiles() {
        let navigation = NavigationState(defaults: defaults)
        ConnectionProfileStore.save([ConnectionProfile(url: "opc.tcp://plc:4840", authType: .userPassword, username: "op")],
                                    to: defaults)
        navigation.recentConnections = ["opc.tcp://plc:4840"]

        ConnectionActions.clearRecentServers(navigationState: navigation)

        XCTAssertTrue(ConnectionProfileStore.load(from: defaults).isEmpty)
        XCTAssertTrue(navigation.recentConnections.isEmpty)
    }

    func test_connectsWithoutInput_onlyForProfilesThatNeedNothing() {
        func profile(auth: OPCUAClientConfiguration.AuthenticationType, mode: OPCUAEndpoint.SecurityMode?,
                     user: String? = nil, remember: Bool = false, reversePort: UInt16? = nil) -> ConnectionProfile {
            ConnectionProfile(url: "opc.tcp://plc:4840", securityMode: mode, authType: auth, username: user,
                              rememberPassword: remember, reversePort: reversePort)
        }
        let allow = ConnectionActions.connectsWithoutInput
        XCTAssertTrue(allow(profile(auth: .anonymous, mode: OPCUAEndpoint.SecurityMode.none), false, false))
        XCTAssertFalse(allow(profile(auth: .anonymous, mode: .signAndEncrypt), false, false),
                       "A secure profile needs a server certificate trusted before")
        XCTAssertTrue(allow(profile(auth: .anonymous, mode: .signAndEncrypt), false, true))
        XCTAssertFalse(allow(profile(auth: .anonymous, mode: nil), false, false), "Unknown mode counts as secure")
        XCTAssertTrue(allow(profile(auth: .userPassword, mode: OPCUAEndpoint.SecurityMode.none, user: "op", remember: true),
                            true, false))
        XCTAssertFalse(allow(profile(auth: .userPassword, mode: OPCUAEndpoint.SecurityMode.none, user: "op", remember: true),
                             false, false), "No password in the Keychain")
        XCTAssertFalse(allow(profile(auth: .certificate, mode: .sign), false, true))
        XCTAssertFalse(allow(profile(auth: .anonymous, mode: OPCUAEndpoint.SecurityMode.none, reversePort: 4843),
                             false, false), "A reverse wait is never started unattended")
    }

    // Certificate trust

    func test_trust_neverAcceptsACertificateOutsideItsValidity() throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "OPC_playerTests-LifecycleTrust-\(UUID().uuidString)", directoryHint: .isDirectory)
        CertificateTrustStore.useDirectoryForTesting(folder)
        defer {
            // Back to the run's store; nil would be the user's Application Support.
            CertificateTrustStore.useDirectoryForTesting(TestPaths.pki)
            try? FileManager.default.removeItem(at: folder)
        }
        let expired = CertificateFixtures.der(CertificateFixtures.expiredPEM)
        XCTAssertEqual(CertificateTrustStore.pin(expired, ignoringTimeValidity: true, forServer: "opc.tcp://old:4840"),
                       .trusted)
        XCTAssertTrue(CertificateTrustStore.isPinned(expired))
        XCTAssertFalse(CertificateTrustStore.isTrusted(expired), "A 2.0 beta time override is no trust")
        XCTAssertFalse(CertificateTrustStore.hasTrustedCertificate(forServer: "opc.tcp://old:4840"))

        let leaf = CertificateFixtures.der(CertificateFixtures.leafPEM)
        XCTAssertEqual(CertificateTrustStore.pin(leaf, forServer: "opc.tcp://plc:4840"), .trusted)
        XCTAssertTrue(CertificateTrustStore.hasTrustedCertificate(forServer: "opc.tcp://PLC:4840"))
        XCTAssertFalse(CertificateTrustStore.hasTrustedCertificate(forServer: "opc.tcp://plc:4841"))
        let later = try XCTUnwrap(Calendar.current.date(byAdding: .year, value: 200, to: .now))
        XCTAssertFalse(CertificateTrustStore.hasTrustedCertificate(forServer: "opc.tcp://plc:4840", now: later))
    }

    // UI decisions

    func test_performanceNotifications_openThePerformanceWindow() {
        XCTAssertEqual(AppNotifier.windowID(forKind: PerformanceNotifier.category), WindowID.performanceTest)
        XCTAssertNil(AppNotifier.windowID(forKind: AppNotifier.categoryAlarm))
        XCTAssertNil(AppNotifier.windowID(forKind: nil))
    }

    func test_trendChart_labelsDaysForLongRanges() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertFalse(MonitorTrendChart.showsDays(start: start, end: start.addingTimeInterval(3600)))
        XCTAssertFalse(MonitorTrendChart.showsDays(start: start, end: start.addingTimeInterval(86_400)))
        XCTAssertTrue(MonitorTrendChart.showsDays(start: start, end: start.addingTimeInterval(3 * 86_400)))
        XCTAssertTrue(MonitorTrendChart.showsDays(start: start.addingTimeInterval(3 * 86_400), end: start))
        XCTAssertNotEqual(MonitorTrendChart.axisFormat(start: start, end: start.addingTimeInterval(60)),
                          MonitorTrendChart.axisFormat(start: start, end: start.addingTimeInterval(3 * 86_400)))
    }

    func test_explorerNotice_followsTheAddressSpaceGeneration() {
        XCTAssertFalse(ExplorerConnectionContext.addressSpaceChanged(scanned: nil, current: 3), "No scan yet")
        XCTAssertFalse(ExplorerConnectionContext.addressSpaceChanged(scanned: 3, current: 3))
        XCTAssertTrue(ExplorerConnectionContext.addressSpaceChanged(scanned: 3, current: 4))
    }

    func test_useAsEventNotifier_fillsTheDraftAndOpensEvents() {
        let main = makeModel()
        let navigation = TestEnvironment.navigationState(defaults)
        let area = OPCUANodeId(namespaceIndex: 2, stringId: "Area1")
        BrowserNodeActions.useAsEventNotifier(area, name: "Area 1", of: main, in: navigation)
        XCTAssertEqual(main.subscriptionViewModel.eventMonitorDraft.notifier, area)
        XCTAssertEqual(main.subscriptionViewModel.eventMonitorDraft.notifierName, "Area 1")
        XCTAssertEqual(navigation.selectedTab, .events)

        BrowserNodeActions.useAsEventNotifier(area, name: "", of: main, in: navigation)
        XCTAssertEqual(main.subscriptionViewModel.eventMonitorDraft.notifierName, area.toString())

        XCTAssertTrue(BrowserNodeActions.canNotifyEvents(nodeClass: .object, eventNotifier: nil))
        XCTAssertTrue(BrowserNodeActions.canNotifyEvents(nodeClass: .object, eventNotifier: 1))
        XCTAssertFalse(BrowserNodeActions.canNotifyEvents(nodeClass: .object, eventNotifier: 0))
        XCTAssertFalse(BrowserNodeActions.canNotifyEvents(nodeClass: .variable, eventNotifier: nil))
    }

    func test_useAsEventNotifierChecked_readsTheAttributeFirst() async throws {
        let url = try startServer()
        let main = makeModel()
        let navigation = TestEnvironment.navigationState(defaults)
        await main.connect(to: url)
        XCTAssertTrue(main.isConnected)

        // The Server object reports events (SubscribeToEvents).
        let serverObject = OPCUANodeId(numericId: 2253)
        await BrowserNodeActions.useAsEventNotifierChecked(serverObject, name: "Server", of: main, in: navigation)
        XCTAssertEqual(main.subscriptionViewModel.eventMonitorDraft.notifier, serverObject)
        XCTAssertEqual(navigation.selectedTab, .events)

        // A folder without the bit is refused with a hint; the draft stays.
        navigation.selectedTab = .browser
        await BrowserNodeActions.useAsEventNotifierChecked(OPCUANodeId(numericId: 86), name: "Types",
                                                           of: main, in: navigation)
        XCTAssertEqual(main.subscriptionViewModel.eventMonitorDraft.notifier, serverObject)
        XCTAssertEqual(navigation.selectedTab, .browser)

        XCTAssertEqual(BrowserNodeActions.eventNotifier(from: value(.byte(5), .byte)), 5)
        XCTAssertNil(BrowserNodeActions.eventNotifier(from: value(.int32(1), .int32)))
        XCTAssertNil(BrowserNodeActions.eventNotifier(from: OPCUADataValue(
            value: OPCUAVariant(typedValue: .byte(1), type: .byte), status: OPCUAStatusCode(code: 0x8035_0000))))
    }

    func test_readOnlyMethodList_isTheServicesList() {
        for id: UInt32 in [3875, 12912, 11492] {
            XCTAssertTrue(OPCUAService.isAllowedWhenReadOnly(OPCUANodeId(numericId: id)))
            XCTAssertTrue(BrowserNodeActions.canCall(OPCUANodeId(numericId: id), readOnly: true))
        }
        XCTAssertFalse(BrowserNodeActions.canCall(OPCUANodeId(numericId: 11489), readOnly: true))
        XCTAssertTrue(BrowserNodeActions.canCall(OPCUANodeId(numericId: 11489), readOnly: false))
    }

    // Helpers

    private static var noneConfiguration: OPCUAClientConfiguration {
        var config = OPCUAClientConfiguration()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        return config
    }

    private func makeModel() -> MainViewModel {
        let main = TestEnvironment.mainViewModel(defaults)
        main.opcuaService.persistToDatabase = false
        main.configuration = Self.noneConfiguration
        main.connectionViewModel.postsConnectFailureToast = false
        models.append(main)
        return main
    }

    private func startServer() throws -> String {
        let server = OPCUASimulationServer()
        let port = try Self.freePort()
        try server.start(onPort: port)
        self.server = server
        return "opc.tcp://localhost:\(port)"
    }

    private func value(_ typed: VariantValue, _ type: OPCUABuiltinType) -> OPCUADataValue {
        OPCUADataValue(value: OPCUAVariant(typedValue: typed, type: type))
    }

    private func waitUntil(timeout: Duration = .seconds(15), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Condition not met in time") }
            try await Task.sleep(for: .milliseconds(50))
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
