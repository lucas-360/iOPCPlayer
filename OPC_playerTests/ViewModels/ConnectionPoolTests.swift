//
//  ConnectionPoolTests.swift
//  OPC_playerTests
//
//  Connection pool: "Add Server…" leaves no ghost connection behind, the
//  per-connection browser/monitor state is swapped on activation, exactly
//  one connection is active, the type registry follows it, cycling wraps
//  around and closing keeps the last connection. All offline except one test
//  that needs a real session (in-process simulation server on a free port).
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class ConnectionPoolTests: XCTestCase {

    private var previousRegistry: CustomTypeRegistry?

    override func setUp() async throws {
        try await super.setUp()
        // `active` is a process-wide static; pools in these tests repoint it.
        previousRegistry = CustomTypeRegistry.active
    }

    override func tearDown() async throws {
        CustomTypeRegistry.active = previousRegistry
        previousRegistry = nil
        try await super.tearDown()
    }

    // Helpers

    /// Counts as used (a session is being set up), without a server.
    private func markUsed(_ connection: ServerConnection) {
        connection.viewModel.connectionState = .connecting
    }

    /// A pool with `count` used connections, the last one active.
    private func makePool(count: Int, navigation: NavigationState) -> ConnectionPool {
        let pool = TestEnvironment.pool()
        markUsed(pool.active)
        for _ in 1..<max(count, 1) {
            markUsed(TestEnvironment.addConnection(to: pool, navigationState: navigation))
        }
        return pool
    }

    private func assertSingleActive(_ pool: ConnectionPool, file: StaticString = #filePath, line: UInt = #line) {
        let active = pool.connections.filter(\.viewModel.isActiveConnection)
        XCTAssertEqual(active.count, 1, "Exactly one connection is active", file: file, line: line)
        XCTAssertEqual(active.first?.id, pool.activeID, file: file, line: line)
        XCTAssertTrue(CustomTypeRegistry.active === pool.activeViewModel.opcuaService.typeRegistry,
                      "The registry follows the active connection", file: file, line: line)
    }

    // Reuse and discard

    func test_unusedFirstConnection_isReused() {
        let pool = TestEnvironment.pool()
        let navigation = TestEnvironment.navigationState()
        let firstID = pool.activeID
        let added = TestEnvironment.addConnection(to: pool, navigationState: navigation)
        XCTAssertEqual(added.id, firstID, "A never-connected entry is reused, not duplicated")
        XCTAssertEqual(pool.connections.count, 1)
    }

    func test_unusedEntry_isReusedAfterSwitchingBack() {
        let navigation = TestEnvironment.navigationState()
        let pool = makePool(count: 1, navigation: navigation)
        let firstID = pool.activeID
        let added = TestEnvironment.addConnection(to: pool, navigationState: navigation)
        XCTAssertEqual(pool.connections.count, 2)
        pool.activate(firstID, navigationState: navigation)

        let again = TestEnvironment.addConnection(to: pool, navigationState: navigation)
        XCTAssertEqual(again.id, added.id, "The unused entry is offered again")
        XCTAssertEqual(pool.connections.count, 2)
        XCTAssertEqual(pool.activeID, added.id)

        pool.discardIfUnused(navigationState: navigation)
        XCTAssertEqual(pool.connections.count, 1)
        XCTAssertEqual(pool.activeID, firstID)
        assertSingleActive(pool)
    }

    func test_discardIfUnused_afterDiscovery_removesProvisionalConnection() async throws {
        let server = OPCUASimulationServer()
        let port = try TestEnvironment.startOnFreePort(server)
        defer { server.stop() }

        let pool = TestEnvironment.pool()
        let navigation = TestEnvironment.navigationState()
        let first = pool.activeViewModel
        let firstID = pool.activeID
        XCTAssertFalse(first.opcuaService.persistToDatabase, "Isolated settings: no recording")
        try await first.opcuaService.connect(to: "opc.tcp://localhost:\(port)",
                                             configuration: TestEnvironment.plainConfiguration)
        XCTAssertTrue(first.hasEverConnected)

        let added = TestEnvironment.addConnection(to: pool, navigationState: navigation)
        XCTAssertEqual(pool.connections.count, 2)
        // A discovery (here without a URL, so no network) marks the URL as used,
        // but the entry still never had a session.
        added.viewModel.serverUrl = ""
        await added.viewModel.discoverEndpoints()
        XCTAssertTrue(added.viewModel.hasUsedServerUrl)

        pool.discardIfUnused(navigationState: navigation)
        XCTAssertEqual(pool.connections.count, 1)
        XCTAssertEqual(pool.activeID, firstID)

        await pool.disconnectAll()
        XCTAssertFalse(first.opcuaService.hasClient)
    }

    // Activation

    func test_activate_swapsTheConnectionSnapshot() {
        let navigation = TestEnvironment.navigationState()
        let pool = makePool(count: 1, navigation: navigation)
        let first = pool.active
        let itemID = OPCUAMonitoredItem.Key(subscriptionId: 3, monitoredItemId: 7)
        let selection: Set<UUID> = [UUID()]
        navigation.browserSelection = selection
        navigation.browserSearchText = "Pump"
        navigation.browserShowSearchResults = true
        navigation.monitorSearchText = "Temp"
        navigation.monitorSelection = [itemID]
        navigation.monitorSelectedItemID = itemID
        navigation.publishingPaused = true

        let second = TestEnvironment.addConnection(to: pool, navigationState: navigation)
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertTrue(navigation.browserSelection.isEmpty, "A new connection starts with its own state")
        XCTAssertEqual(navigation.browserSearchText, "")
        XCTAssertFalse(navigation.browserShowSearchResults)
        XCTAssertEqual(navigation.monitorSearchText, "")
        XCTAssertTrue(navigation.monitorSelection.isEmpty)
        XCTAssertNil(navigation.monitorSelectedItemID)
        XCTAssertFalse(navigation.publishingPaused)
        navigation.browserSearchText = "Second"

        pool.activate(first.id, navigationState: navigation)
        XCTAssertEqual(navigation.browserSelection, selection)
        XCTAssertEqual(navigation.browserSearchText, "Pump")
        XCTAssertTrue(navigation.browserShowSearchResults)
        XCTAssertEqual(navigation.monitorSearchText, "Temp")
        XCTAssertEqual(navigation.monitorSelection, [itemID])
        XCTAssertEqual(navigation.monitorSelectedItemID, itemID)
        XCTAssertTrue(navigation.publishingPaused)
        assertSingleActive(pool)

        pool.activate(second.id, navigationState: navigation)
        XCTAssertEqual(navigation.browserSearchText, "Second")
        XCTAssertFalse(navigation.publishingPaused)
        assertSingleActive(pool)
    }

    func test_activate_unknownOrActiveID_changesNothing() {
        let navigation = TestEnvironment.navigationState()
        let pool = makePool(count: 2, navigation: navigation)
        let activeID = pool.activeID
        navigation.browserSearchText = "kept"
        pool.activate(UUID(), navigationState: navigation)
        pool.activate(activeID, navigationState: navigation)
        XCTAssertEqual(pool.activeID, activeID)
        XCTAssertEqual(navigation.browserSearchText, "kept", "Re-activating doesn't restore an old snapshot")
        assertSingleActive(pool)
    }

    // Cycling

    func test_cycle_wrapsAroundInBothDirections() {
        let navigation = TestEnvironment.navigationState()
        let pool = makePool(count: 3, navigation: navigation)
        let ids = pool.connections.map(\.id)
        XCTAssertEqual(pool.activeID, ids[2])

        pool.cycle(by: 1, navigationState: navigation)
        XCTAssertEqual(pool.activeID, ids[0], "Next after the last is the first")
        assertSingleActive(pool)
        pool.cycle(by: -1, navigationState: navigation)
        XCTAssertEqual(pool.activeID, ids[2], "Previous before the first is the last")
        pool.cycle(by: -1, navigationState: navigation)
        XCTAssertEqual(pool.activeID, ids[1])
        assertSingleActive(pool)
    }

    func test_cycle_withOneConnection_isNoOp() {
        let navigation = TestEnvironment.navigationState()
        let pool = makePool(count: 1, navigation: navigation)
        let id = pool.activeID
        pool.cycle(by: 1, navigationState: navigation)
        pool.cycle(by: -1, navigationState: navigation)
        XCTAssertEqual(pool.activeID, id)
        assertSingleActive(pool)
    }

    // Closing

    func test_close_inactiveConnection_keepsTheActiveOne() async {
        let navigation = TestEnvironment.navigationState()
        let pool = makePool(count: 3, navigation: navigation)
        let activeID = pool.activeID
        let inactive = pool.connections[0].id
        await pool.close(inactive, navigationState: navigation)
        XCTAssertEqual(pool.connections.count, 2)
        XCTAssertFalse(pool.connections.contains { $0.id == inactive })
        XCTAssertEqual(pool.activeID, activeID)
        assertSingleActive(pool)
    }

    func test_close_activeConnection_activatesAnotherAndRestoresItsState() async {
        let navigation = TestEnvironment.navigationState()
        let pool = makePool(count: 1, navigation: navigation)
        let first = pool.active
        navigation.browserSearchText = "first"
        let second = TestEnvironment.addConnection(to: pool, navigationState: navigation)
        markUsed(second)
        navigation.browserSearchText = "second"

        await pool.close(second.id, navigationState: navigation)
        XCTAssertEqual(pool.connections.map(\.id), [first.id])
        XCTAssertEqual(pool.activeID, first.id)
        XCTAssertEqual(navigation.browserSearchText, "first", "The remaining connection's state comes back")
        assertSingleActive(pool)
    }

    func test_close_lastConnection_staysAndUnknownIDIsIgnored() async {
        let navigation = TestEnvironment.navigationState()
        let pool = makePool(count: 1, navigation: navigation)
        let id = pool.activeID
        await pool.close(id, navigationState: navigation)
        XCTAssertEqual(pool.connections.map(\.id), [id], "The last connection always stays")
        await pool.close(UUID(), navigationState: navigation)
        XCTAssertEqual(pool.connections.count, 1)
        assertSingleActive(pool)
    }

    // Counting

    func test_connectedCount_countsOnlyConnectedViewModels() {
        let navigation = TestEnvironment.navigationState()
        let pool = makePool(count: 3, navigation: navigation)
        XCTAssertEqual(pool.connectedCount, 0, "Connecting is not connected")
        pool.connections[0].viewModel.connectionState = .connected
        pool.connections[2].viewModel.connectionState = .connected
        XCTAssertEqual(pool.connectedCount, 2)
        XCTAssertTrue(pool.hasSeveralConnections)
        pool.connections[2].viewModel.connectionState = .disconnected
        XCTAssertEqual(pool.connectedCount, 1)
    }
}
