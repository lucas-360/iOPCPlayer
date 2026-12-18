//
//  MainViewModelTests.swift
//  OPC_playerTests
//
//  MainViewModel facade: the state a fresh connection starts with, favorites
//  through the facade (persisted in the view model's own UserDefaults suite,
//  never the user's real favorites), history navigation flags, the
//  monitored-item list, the host label and the timeout clamping of the
//  default configuration.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class MainViewModelTests: XCTestCase {

    private func node(_ id: UInt32, _ name: String = "TestNode") -> BrowseTreeNode {
        TestNodeFactory.makeBrowseTreeNode(nodeId: OPCUANodeId(namespaceIndex: 2, numericId: id), displayName: name)
    }

    // Initial state

    func test_freshViewModel_startsDisconnectedAndEmpty() {
        let viewModel = TestEnvironment.mainViewModel()
        XCTAssertEqual(viewModel.connectionState, .disconnected)
        XCTAssertFalse(viewModel.isConnected)
        XCTAssertFalse(viewModel.hasEverConnected)
        XCTAssertTrue(viewModel.rootNodes.isEmpty)
        XCTAssertNil(viewModel.selectedNode)
        XCTAssertTrue(viewModel.browseHistory.isEmpty)
        XCTAssertFalse(viewModel.canGoBack)
        XCTAssertFalse(viewModel.canGoForward)
        XCTAssertTrue(viewModel.subscriptions.isEmpty)
        XCTAssertTrue(viewModel.monitoredItems.isEmpty)
        XCTAssertNil(viewModel.selectedEndpoint)
        XCTAssertFalse(viewModel.persistToDatabase, "Test settings start without recording")
    }

    // Favorites (isolated suite)

    func test_favorites_startEmptyInAnEmptySuite() {
        XCTAssertTrue(TestEnvironment.mainViewModel(isolatedDefaults()).favoriteNodes.isEmpty)
    }

    func test_toggleFavorite_addsRemovesAndPersistsInTheViewModelsSuite() throws {
        let defaults = isolatedDefaults()
        let viewModel = TestEnvironment.mainViewModel(defaults)
        let favorite = node(42)
        XCTAssertFalse(viewModel.isFavorite(favorite))

        viewModel.toggleFavorite(favorite)
        XCTAssertTrue(viewModel.isFavorite(favorite))
        XCTAssertEqual(viewModel.favoriteNodes.map(\.nodeId), [favorite.nodeId])
        XCTAssertNotNil(defaults.data(forKey: FavoritesViewModel.storageKey), "Saved in the injected suite")
        XCTAssertEqual(TestEnvironment.mainViewModel(defaults).favoriteNodes.map(\.nodeId), [favorite.nodeId],
                       "A new view model on the same suite loads it")

        viewModel.toggleFavorite(favorite)
        XCTAssertFalse(viewModel.isFavorite(favorite))
        XCTAssertTrue(viewModel.favoriteNodes.isEmpty)
        XCTAssertTrue(TestEnvironment.mainViewModel(defaults).favoriteNodes.isEmpty)
    }

    func test_favorites_ofOneSuite_areInvisibleToAnother() {
        let first = TestEnvironment.mainViewModel(isolatedDefaults())
        first.toggleFavorite(node(7))
        XCTAssertTrue(TestEnvironment.mainViewModel(isolatedDefaults()).favoriteNodes.isEmpty)
    }

    // History navigation

    func test_canGoBackAndForward_followTheHistoryIndex() {
        let viewModel = TestEnvironment.mainViewModel()
        viewModel.browseHistory = [node(1, "A"), node(2, "B"), node(3, "C")]
        viewModel.historyIndex = 0
        XCTAssertFalse(viewModel.canGoBack)
        XCTAssertTrue(viewModel.canGoForward)
        viewModel.historyIndex = 1
        XCTAssertTrue(viewModel.canGoBack)
        XCTAssertTrue(viewModel.canGoForward)
        viewModel.historyIndex = 2
        XCTAssertTrue(viewModel.canGoBack)
        XCTAssertFalse(viewModel.canGoForward)
    }

    // Monitored items

    func test_monitoredItems_flattenEverySubscriptionInOrder() {
        let viewModel = TestEnvironment.mainViewModel()
        var first = OPCUASubscription(id: 1)
        first.monitoredItems = [
            OPCUAMonitoredItem(id: 10, subscriptionId: 1, nodeId: OPCUANodeId(numericId: 2258), displayName: "Time"),
            OPCUAMonitoredItem(id: 11, subscriptionId: 1, nodeId: OPCUANodeId(numericId: 2259), displayName: "State")
        ]
        var second = OPCUASubscription(id: 2)
        second.monitoredItems = [
            OPCUAMonitoredItem(id: 20, subscriptionId: 2, nodeId: OPCUANodeId(numericId: 2258), displayName: "Time")
        ]
        viewModel.subscriptions = [first, OPCUASubscription(id: 3), second]
        XCTAssertEqual(viewModel.monitoredItems.map(\.monitoredItemId), [10, 11, 20])
        XCTAssertEqual(Set(viewModel.monitoredItems.map(\.id)).count, 3, "The same node in two subscriptions stays apart")
    }

    // Errors

    func test_presentError_setsMessageAndFlag() {
        let viewModel = TestEnvironment.mainViewModel()
        viewModel.presentError("Test error")
        XCTAssertEqual(viewModel.errorMessage, "Test error")
        XCTAssertTrue(viewModel.showError)
    }

    // Host label

    func test_hostLabel() {
        XCTAssertEqual(MainViewModel.hostLabel(for: "opc.tcp://plc:4840"), "plc:4840")
        XCTAssertEqual(MainViewModel.hostLabel(for: "opc.tcp://plc"), "plc")
        XCTAssertEqual(MainViewModel.hostLabel(for: "opc.tcp://192.168.0.10:48010/path"), "192.168.0.10:48010")
        XCTAssertEqual(MainViewModel.hostLabel(for: "opc.tcp://[fe80::1]:4840"), "[fe80::1]:4840",
                       "IPv6 keeps its brackets, so the port stays unambiguous")
        XCTAssertEqual(MainViewModel.hostLabel(for: "not a url"), "not a url")
        XCTAssertEqual(MainViewModel.hostLabel(for: ""), "")
    }

    // Timeouts

    func test_clampedTimeout_neverTraps() {
        let range = 1_000...120_000
        XCTAssertEqual(MainViewModel.clampedTimeout(-5, range), 1_000)
        XCTAssertEqual(MainViewModel.clampedTimeout(Int.min, range), 1_000)
        XCTAssertEqual(MainViewModel.clampedTimeout(0, range), 1_000)
        XCTAssertEqual(MainViewModel.clampedTimeout(1_000, range), 1_000)
        XCTAssertEqual(MainViewModel.clampedTimeout(30_000, range), 30_000)
        XCTAssertEqual(MainViewModel.clampedTimeout(120_000, range), 120_000)
        XCTAssertEqual(MainViewModel.clampedTimeout(Int.max, range), 120_000)
    }

    func test_defaultConfiguration_takesClampedSettings() {
        let defaults = isolatedDefaults()
        defaults.set(-1, forKey: "connectTimeout")
        defaults.set(25_000, forKey: "requestTimeout")
        defaults.set(Int.max, forKey: "sessionTimeout")
        let config = AppSettings.withDefaults(defaults) { MainViewModel.defaultConfiguration() }
        XCTAssertEqual(config.connectTimeout, 1_000)
        XCTAssertEqual(config.requestTimeout, 25_000)
        XCTAssertEqual(config.sessionTimeout, 3_600_000)

        let standard = AppSettings.withDefaults(isolatedDefaults()) { MainViewModel.defaultConfiguration() }
        XCTAssertEqual(standard.connectTimeout, 5_000, "Missing values fall back to the Settings defaults")
        XCTAssertEqual(standard.requestTimeout, 10_000)
        XCTAssertEqual(standard.sessionTimeout, 1_200_000)
    }
}
