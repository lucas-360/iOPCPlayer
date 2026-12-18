//
//  ShellSessionRulesTests.swift
//  OPC_playerTests
//
//  App shell rules of 2.0: server shutdown texts, banner and notification,
//  ⌘F target, Open Recent titles and routing, read-only mode switching and
//  the last-server shortcut.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class ShellSessionRulesTests: XCTestCase {

    /// A suite of this test, removed after it.
    private lazy var defaults: UserDefaults = isolatedDefaults()

    // Server shutdown

    func test_shutdownText_countsDownAndFormats() {
        let start = Date(timeIntervalSince1970: 1_000)
        let notice = ServerShutdownNotice(secondsTillShutdown: 65, reason: "Maintenance", announcedAt: start)
        XCTAssertEqual(ServerShutdownText.secondsLeft(notice, now: start), 65)
        XCTAssertEqual(ServerShutdownText.secondsLeft(notice, now: start.addingTimeInterval(64.2)), 1)
        XCTAssertNil(ServerShutdownText.secondsLeft(notice, now: start.addingTimeInterval(65)))
        XCTAssertEqual(ServerShutdownText.countdown(65), "1:05")
        XCTAssertEqual(ServerShutdownText.countdown(3_723), "1:02:03")
        XCTAssertEqual(ServerShutdownText.countdown(-5), "0:00")
        let detail = ServerShutdownText.detail(notice, now: start)
        XCTAssertTrue(detail.contains("1:05"))
        XCTAssertTrue(detail.contains("Maintenance"))
        XCTAssertTrue(ServerShutdownText.headline(serverName: "PLC", notice: notice, now: start).contains("1:05"))
    }

    func test_shutdownText_withoutCountdownSaysShuttingDown() {
        let notice = ServerShutdownNotice(secondsTillShutdown: 0, reason: "  ", announcedAt: .now)
        XCTAssertNil(ServerShutdownText.secondsLeft(notice, now: .now))
        XCTAssertEqual(ServerShutdownText.headline(serverName: "PLC", notice: notice, now: .now),
                       String(localized: "\("PLC") is shutting down"))
        XCTAssertFalse(ServerShutdownText.detail(notice, now: .now).contains(String(localized: "Reason: \("")")))
    }

    func test_newShutdown_onlyForTheFirstNoticeNotTheCountdown() {
        let first = ServerShutdownNotice(secondsTillShutdown: 30, reason: "", announcedAt: .now)
        let tick = ServerShutdownNotice(secondsTillShutdown: 29, reason: "", announcedAt: .now)
        XCTAssertTrue(AttentionRules.isNewShutdown(from: nil, to: first))
        XCTAssertFalse(AttentionRules.isNewShutdown(from: first, to: tick))
        XCTAssertFalse(AttentionRules.isNewShutdown(from: tick, to: nil))
        XCTAssertFalse(AttentionRules.isNewShutdown(from: nil, to: nil))
    }

    func test_serviceShutdownNotice_feedsTheBannerText() throws {
        let service = TestEnvironment.service()
        let now = Date(timeIntervalSince1970: 5_000)
        service.applyServerStatus([OPCUANodeId(numericId: 2992): [value(.uint32(120), .uint32)],
                                   OPCUANodeId(numericId: 2993): [value(.localizedText("Update"), .localizedText)]],
                                  now: now)
        let notice = try XCTUnwrap(service.serverShutdown)
        XCTAssertEqual(ServerShutdownText.secondsLeft(notice, now: now.addingTimeInterval(20)), 100)
        XCTAssertTrue(ServerShutdownText.detail(notice, now: now).contains("Update"))
        service.applyServerStatus([OPCUANodeId(numericId: 2259): [value(.int32(0), .int32)],
                                   OPCUANodeId(numericId: 2992): [value(.uint32(0), .uint32)]],
                                  now: now)
        XCTAssertNil(service.serverShutdown)
    }

    func test_bannerDismissal_lastsUntilTheAnnouncementEnds() {
        var dismissal = ShutdownBannerDismissal()
        XCTAssertTrue(dismissal.isVisible(hasNotice: true))
        XCTAssertFalse(dismissal.isVisible(hasNotice: false))
        dismissal.dismiss()
        XCTAssertFalse(dismissal.isVisible(hasNotice: true))
        dismissal.noticeChanged(isActive: true)
        XCTAssertFalse(dismissal.isVisible(hasNotice: true), "The countdown keeps it hidden")
        dismissal.noticeChanged(isActive: false)
        XCTAssertTrue(dismissal.isVisible(hasNotice: true), "The next announcement shows again")
    }

    func test_notifier_postsOncePerShutdownAnnouncement() async throws {
        let pool = TestEnvironment.pool()
        let notifier = AppNotifier(pool: pool, navigationState: TestEnvironment.navigationState())
        var deliveries: [AppNotifier.Delivery] = []
        notifier.deliveryOverride = { deliveries.append($0) }
        notifier.isShutdownNotificationEnabled = { true }
        notifier.requestAuthorization = { true }
        notifier.start(registerCategories: false)
        let service = pool.activeViewModel.opcuaService
        let now = Date(timeIntervalSince1970: 9_000)

        service.applyServerStatus([OPCUANodeId(numericId: 2992): [value(.uint32(30), .uint32)]], now: now)
        // Countdown ticks are new notices of the same announcement.
        service.applyServerStatus([OPCUANodeId(numericId: 2992): [value(.uint32(29), .uint32)]],
                                  now: now.addingTimeInterval(1))
        service.applyServerStatus([OPCUANodeId(numericId: 2992): [value(.uint32(28), .uint32)]],
                                  now: now.addingTimeInterval(2))
        try await waitUntil { deliveries.count >= 1 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(deliveries.count, 1)
        XCTAssertEqual(deliveries.first?.connection, pool.activeID)
        XCTAssertEqual(deliveries.first?.category, AppNotifier.categoryConnection)

        // Running again, then a new maintenance shutdown: announced again.
        service.applyServerStatus([OPCUANodeId(numericId: 2259): [value(.int32(0), .int32)],
                                   OPCUANodeId(numericId: 2992): [value(.uint32(0), .uint32)]],
                                  now: now.addingTimeInterval(3))
        service.applyServerStatus([OPCUANodeId(numericId: 2992): [value(.uint32(60), .uint32)]],
                                  now: now.addingTimeInterval(4))
        try await waitUntil { deliveries.count >= 2 }
        XCTAssertEqual(deliveries.count, 2)
    }

    func test_notifier_shutdownSwitchedOffPostsNothing() async throws {
        let pool = TestEnvironment.pool()
        let notifier = AppNotifier(pool: pool, navigationState: TestEnvironment.navigationState())
        var deliveries: [AppNotifier.Delivery] = []
        notifier.deliveryOverride = { deliveries.append($0) }
        notifier.isShutdownNotificationEnabled = { false }
        notifier.requestAuthorization = { true }
        notifier.start(registerCategories: false)
        pool.activeViewModel.opcuaService.applyServerStatus(
            [OPCUANodeId(numericId: 2992): [value(.uint32(30), .uint32)]], now: .now)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(deliveries.isEmpty)
    }

    /// The service publishes on the main queue; the notifier then posts from a task.
    private func waitUntil(timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func value(_ typed: VariantValue, _ type: OPCUABuiltinType) -> OPCUADataValue {
        OPCUADataValue(value: OPCUAVariant(typedValue: typed, type: type))
    }

    // Reconnect stopped (observable mirror)

    func test_reconnectStopped_followsTheMirror() {
        let viewModel = TestEnvironment.mainViewModel()
        XCTAssertFalse(viewModel.isReconnectStopped)
        XCTAssertFalse(AttentionRules.reconnectStopped(viewModel))
        XCTAssertEqual(ConnectionLight.phase(of: viewModel), .disconnected)
    }

    func test_staleMonitor_keptAfterADropWithItems() {
        XCTAssertTrue(MainContentView.keepsStaleMonitor(isRestoring: true, hasEverConnected: false, hasItems: false))
        XCTAssertTrue(MainContentView.keepsStaleMonitor(isRestoring: false, hasEverConnected: true, hasItems: true))
        XCTAssertFalse(MainContentView.keepsStaleMonitor(isRestoring: false, hasEverConnected: true, hasItems: false))
        XCTAssertFalse(MainContentView.keepsStaleMonitor(isRestoring: false, hasEverConnected: false, hasItems: true),
                       "Never connected: onboarding, not stale values")
    }

    // ⌘F

    func test_findCommand_targetsTheMonitorSearchWhereTheMonitorIsActive() {
        XCTAssertEqual(FindCommandTarget.resolve(mainWindowIsKey: false, monitorWindowIsKey: true, selectedTab: .browser,
                                                 monitorPoppedOut: true, connected: false), .monitorSearch)
        XCTAssertEqual(FindCommandTarget.resolve(mainWindowIsKey: true, monitorWindowIsKey: false, selectedTab: .monitor,
                                                 monitorPoppedOut: false, connected: false), .monitorSearch)
        XCTAssertEqual(FindCommandTarget.resolve(mainWindowIsKey: true, monitorWindowIsKey: false, selectedTab: .monitor,
                                                 monitorPoppedOut: true, connected: true), .globalSearch,
                       "A popped-out monitor leaves a placeholder in the tab")
        XCTAssertEqual(FindCommandTarget.resolve(mainWindowIsKey: true, monitorWindowIsKey: false, selectedTab: .browser,
                                                 monitorPoppedOut: false, connected: true), .globalSearch)
        XCTAssertNil(FindCommandTarget.resolve(mainWindowIsKey: true, monitorWindowIsKey: false, selectedTab: .browser,
                                               monitorPoppedOut: false, connected: false))
        XCTAssertNil(FindCommandTarget.resolve(mainWindowIsKey: false, monitorWindowIsKey: false, selectedTab: .monitor,
                                               monitorPoppedOut: false, connected: true), "Other windows keep ⌘F")
    }

    func test_keyWindowIdentifier_matchesTheScene() {
        XCTAssertTrue(KeyWindowObserver.isWindow("data-monitor-AppWindow-1", ofScene: WindowID.monitor))
        XCTAssertTrue(KeyWindowObserver.isWindow("data-monitor", ofScene: WindowID.monitor))
        XCTAssertFalse(KeyWindowObserver.isWindow("data-monitorx", ofScene: WindowID.monitor))
        XCTAssertFalse(KeyWindowObserver.isWindow("main-AppWindow-1", ofScene: WindowID.monitor))
        XCTAssertFalse(KeyWindowObserver.isWindow(nil, ofScene: WindowID.monitor))
    }

    // Open Recent

    func test_recentMenuTitle_namesAndURL() {
        XCTAssertEqual(ServerNaming.recentMenuTitle(name: "Line 3", url: "opc.tcp://plc3:4840"), "Line 3 · opc.tcp://plc3:4840")
        XCTAssertEqual(ServerNaming.recentMenuTitle(name: nil, url: " opc.tcp://plc3:4840 "), "opc.tcp://plc3:4840")
        XCTAssertEqual(ServerNaming.recentMenuTitle(name: "plc3:4840", url: "opc.tcp://plc3"), "opc.tcp://plc3",
                       "A name that is only host:port adds nothing")
    }

    func test_recentTitle_prefersCustomNameThenAliasThenServerName() {
        let aliases = ServerAliasStore(defaults: defaults)
        let url = "opc.tcp://press:4840"
        var profile = ConnectionProfile(url: url, serverName: "S7-1500")
        XCTAssertEqual(ServerNaming.recentTitle(for: profile, aliases: aliases), "S7-1500 · \(url)")
        aliases.setAlias("Press", for: url)
        XCTAssertEqual(ServerNaming.recentTitle(for: profile, aliases: aliases), "Press · \(url)")
        profile.customName = "Press (admin)"
        XCTAssertEqual(ServerNaming.recentTitle(for: profile, aliases: aliases), "Press (admin) · \(url)")
    }

    private func candidate(_ url: String, id: UUID = UUID(), serving: Bool = false,
                           stopped: Bool = false) -> RecentServerRoute.Candidate {
        RecentServerRoute.Candidate(id: id, url: url, isServing: serving, isReconnectStopped: stopped)
    }

    func test_recentRoute_showsAConnectionThatServesTheServer() {
        let press = candidate("opc.tcp://press:4840/", serving: true)
        let idle = candidate("")
        XCTAssertEqual(RecentServerRoute.resolve(url: "opc.tcp://press:4840", asAdditionalConnection: true,
                                                 connections: [idle, press], activeID: idle.id),
                       .activate(press.id))
        let stopped = candidate("opc.tcp://press:4840", stopped: true)
        XCTAssertEqual(RecentServerRoute.resolve(url: "opc.tcp://press:4840", asAdditionalConnection: false,
                                                 connections: [idle, stopped], activeID: idle.id),
                       .activate(stopped.id), "A stopped reconnect still holds the server's session")
    }

    func test_recentRoute_additionalConnectionKeepsAStoppedSession() {
        let stopped = candidate("opc.tcp://press:4840", stopped: true)
        XCTAssertEqual(RecentServerRoute.resolve(url: "opc.tcp://oven:4840", asAdditionalConnection: true,
                                                 connections: [stopped], activeID: stopped.id),
                       .addAndOpen)
        let connected = candidate("opc.tcp://press:4840", serving: true)
        XCTAssertEqual(RecentServerRoute.resolve(url: "opc.tcp://oven:4840", asAdditionalConnection: true,
                                                 connections: [connected], activeID: connected.id),
                       .addAndOpen)
    }

    func test_recentRoute_otherwiseOpensTheDialogOnTheShownConnection() {
        let idle = candidate("opc.tcp://press:4840")
        XCTAssertEqual(RecentServerRoute.resolve(url: "opc.tcp://oven:4840", asAdditionalConnection: true,
                                                 connections: [idle], activeID: idle.id),
                       .open, "Nothing to keep: no extra connection")
        let connected = candidate("opc.tcp://press:4840", serving: true)
        XCTAssertEqual(RecentServerRoute.resolve(url: "opc.tcp://oven:4840", asAdditionalConnection: false,
                                                 connections: [connected], activeID: connected.id),
                       .open)
        XCTAssertEqual(RecentServerRoute.resolve(url: "opc.tcp://press:4840", asAdditionalConnection: false,
                                                 connections: [idle], activeID: idle.id),
                       .open, "A disconnected entry of the same server is not in use")
    }

    func test_lastProfile_isTheNewestStoredProfile() {
        XCTAssertNil(ConnectionActions.lastProfile(from: defaults))
        let newest = ConnectionProfile(url: "opc.tcp://a:4840", serverName: "A")
        let older = ConnectionProfile(url: "opc.tcp://b:4840", serverName: "B")
        ConnectionProfileStore.save([newest, older], to: defaults)
        XCTAssertEqual(ConnectionActions.lastProfile(from: defaults)?.url, newest.url)
    }

    // Read-only mode

    func test_readOnly_onlyAllowingWritesToALiveSessionAsks() {
        XCTAssertTrue(ReadOnlyMode.needsConfirmation(enabling: false, hasSession: true))
        XCTAssertFalse(ReadOnlyMode.needsConfirmation(enabling: true, hasSession: true))
        XCTAssertFalse(ReadOnlyMode.needsConfirmation(enabling: false, hasSession: false))
    }

    func test_readOnly_switchesBeforeConnectingWithoutAsking() {
        let viewModel = TestEnvironment.mainViewModel()
        XCTAssertTrue(ReadOnlyMode.set(true, for: viewModel, pool: nil))
        XCTAssertTrue(viewModel.isReadOnly)
        XCTAssertTrue(viewModel.opcuaService.isReadOnly)
        XCTAssertTrue(ReadOnlyMode.set(false, for: viewModel, pool: nil))
        XCTAssertFalse(viewModel.isReadOnly)
        XCTAssertFalse(viewModel.opcuaService.isReadOnly)
    }
}
