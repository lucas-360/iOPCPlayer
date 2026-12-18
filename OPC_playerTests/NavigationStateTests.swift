//
//  NavigationStateTests.swift
//  OPC_playerTests
//
//  NavigationState: UI state kept across launches, the recent-connection
//  list (dedupe, cap of 10, newest first, persistence round-trip including
//  removeAll) and Clear Menu. Every test works on its own UserDefaults suite,
//  so the user's real tabs and recent servers are never read or changed.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class NavigationStateTests: XCTestCase {

    /// The suite of this test; every NavigationState of a test shares it,
    /// which is what "across launches" means here.
    private lazy var defaults: UserDefaults = isolatedDefaults()

    private func makeState() -> NavigationState {
        NavigationState(defaults: defaults)
    }

    // UI state across launches

    func test_uiState_defaultsWithoutStoredValues() {
        let state = makeState()
        XCTAssertEqual(state.selectedTab, .browser)
        XCTAssertTrue(state.showSidebar, "A missing key means visible, not false")
        XCTAssertTrue(state.showStatusBar)
        XCTAssertFalse(state.showMonitorPanel)
        XCTAssertTrue(state.recentConnections.isEmpty)
    }

    func test_uiState_persistsAcrossInstances() {
        let state = makeState()
        state.selectedTab = .events
        state.showSidebar = false
        state.showStatusBar = false
        state.showMonitorPanel = true
        let next = makeState()
        XCTAssertEqual(next.selectedTab, .events)
        XCTAssertFalse(next.showSidebar)
        XCTAssertFalse(next.showStatusBar)
        XCTAssertTrue(next.showMonitorPanel)
        XCTAssertEqual(defaults.string(forKey: NavigationState.selectedTabKey), NavigationTab.events.storageKey)
    }

    func test_uiState_creatingAnInstanceWritesNothing() {
        _ = makeState()
        XCTAssertNil(defaults.object(forKey: NavigationState.sidebarKey), "Loading must not store defaults")
        XCTAssertNil(defaults.object(forKey: NavigationState.selectedTabKey))
        XCTAssertNil(defaults.object(forKey: NavigationState.monitorPanelKey))
    }

    func test_uiState_unknownTabFallsBack() {
        defaults.set("Node Browser v1", forKey: NavigationState.selectedTabKey)
        XCTAssertEqual(makeState().selectedTab, .browser)
    }

    func test_separateSuites_doNotShareState() {
        let state = makeState()
        state.pushRecent("opc.tcp://a:4840")
        state.selectedTab = .events
        let other = NavigationState(defaults: isolatedDefaults())
        XCTAssertTrue(other.recentConnections.isEmpty)
        XCTAssertEqual(other.selectedTab, .browser)
    }

    // pushRecent behavior

    func test_pushRecent_dedupesAndMovesToFront() {
        let nav = makeState()
        nav.pushRecent("opc.tcp://a:4840")
        nav.pushRecent("opc.tcp://b:4840")
        nav.pushRecent("opc.tcp://a:4840")   // re-push an existing url

        XCTAssertEqual(nav.recentConnections, ["opc.tcp://a:4840", "opc.tcp://b:4840"],
                       "Re-pushing moves the entry to the front without duplicating it")
    }

    func test_pushRecent_ordersNewestFirst() {
        let nav = makeState()
        nav.pushRecent("opc.tcp://a:4840")
        nav.pushRecent("opc.tcp://b:4840")
        nav.pushRecent("opc.tcp://c:4840")

        XCTAssertEqual(nav.recentConnections, ["opc.tcp://c:4840", "opc.tcp://b:4840", "opc.tcp://a:4840"])
    }

    func test_pushRecent_capsAtTen() {
        let nav = makeState()
        for i in 0..<12 {
            nav.pushRecent("opc.tcp://host\(i):4840")
        }

        XCTAssertEqual(nav.recentConnections.count, 10, "List is capped at 10 entries")
        XCTAssertEqual(nav.recentConnections.first, "opc.tcp://host11:4840", "Newest is first")
        XCTAssertEqual(nav.recentConnections.last, "opc.tcp://host2:4840", "Oldest kept is host2")
        XCTAssertFalse(nav.recentConnections.contains("opc.tcp://host0:4840"), "Oldest entries drop off")
        XCTAssertFalse(nav.recentConnections.contains("opc.tcp://host1:4840"), "Oldest entries drop off")
    }

    // Persistence round-trip (UserDefaults, JSON [String])

    func test_pushRecent_persistsAcrossInstances() {
        let nav = makeState()
        nav.pushRecent("opc.tcp://one:4840")
        nav.pushRecent("opc.tcp://two:4840")

        // A fresh instance loads the persisted list.
        XCTAssertEqual(makeState().recentConnections, ["opc.tcp://two:4840", "opc.tcp://one:4840"])
    }

    func test_pushRecent_persistenceFormat() throws {
        let nav = makeState()
        nav.pushRecent("opc.tcp://a:4840")
        nav.pushRecent("opc.tcp://b:4840")

        let data = try XCTUnwrap(defaults.data(forKey: NavigationState.recentConnectionsKey),
                                 "pushRecent must persist under \(NavigationState.recentConnectionsKey)")
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: data), ["opc.tcp://b:4840", "opc.tcp://a:4840"])
    }

    func test_recentConnections_removeAll_persistsEmpty() throws {
        let nav = makeState()
        nav.pushRecent("opc.tcp://a:4840")
        nav.pushRecent("opc.tcp://b:4840")
        XCTAssertFalse(nav.recentConnections.isEmpty)

        nav.recentConnections.removeAll()
        XCTAssertTrue(nav.recentConnections.isEmpty)

        // Persisted as an empty list: a fresh instance loads nothing…
        XCTAssertTrue(makeState().recentConnections.isEmpty)

        // …and the raw payload decodes to an empty array (key not dropped).
        let data = try XCTUnwrap(defaults.data(forKey: NavigationState.recentConnectionsKey),
                                 "removeAll must persist an empty list, not drop the key")
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: data), [])
    }

    func test_clearRecentConnections_alsoClearsTheDialogsRecentServers() {
        let nav = makeState()
        nav.pushRecent("opc.tcp://a:4840")
        defaults.set(Data([1, 2, 3]), forKey: NavigationState.recentServersKey)

        nav.clearRecentConnections()
        XCTAssertTrue(nav.recentConnections.isEmpty)
        XCTAssertNil(defaults.object(forKey: NavigationState.recentServersKey))
        XCTAssertTrue(makeState().recentConnections.isEmpty)
    }

    func test_recentConnections_corruptPayloadLoadsEmpty() {
        defaults.set(Data("not json".utf8), forKey: NavigationState.recentConnectionsKey)
        XCTAssertTrue(makeState().recentConnections.isEmpty)
    }
}
