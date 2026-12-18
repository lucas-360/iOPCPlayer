//
//  FavoritesViewModelTests.swift
//  OPC_playerTests
//
//  Tests for FavoritesViewModel CRUD and persistence.
//  Every test persists into its own UserDefaults suite; the app's real
//  `favoriteNodes` entry (shared sandbox container) is never read or written.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

// MainActor-isolated: MainViewModel and the non-Sendable UserDefaults stay
// on one actor, so no values cross isolation boundaries.
@MainActor
class FavoritesViewModelTests: XCTestCase {

    /// Isolated UserDefaults suite, removed when the test ends.
    private func makeIsolatedDefaults() throws -> UserDefaults {
        let suiteName = "OPC_playerTests.Favorites.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock {
            UserDefaults().removePersistentDomain(forName: suiteName)
        }
        return defaults
    }

    /// MainViewModel whose favorites persist into `defaults`, starting empty
    /// (its init may have loaded the real favorites; they are discarded).
    @MainActor
    private func makeMainViewModel(defaults: UserDefaults) -> MainViewModel {
        let mainVM = TestEnvironment.mainViewModel()
        mainVM.favoritesVM.defaults = defaults
        mainVM.favoriteNodes = []
        return mainVM
    }

    // Toggle Favorites

    func test_toggleFavorite_addsNode() async throws {
        let defaults = try makeIsolatedDefaults()
        do {
            let mainVM = makeMainViewModel(defaults: defaults)
            let node = TestNodeFactory.makeBrowseTreeNode(
                nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 100),
                displayName: "Sensor1"
            )
            mainVM.toggleFavorite(node)
            XCTAssertEqual(mainVM.favoriteNodes.count, 1)
            XCTAssertEqual(mainVM.favoriteNodes.first?.displayName, "Sensor1")
        }
    }

    func test_toggleFavorite_removesExistingNode() async throws {
        let defaults = try makeIsolatedDefaults()
        do {
            let mainVM = makeMainViewModel(defaults: defaults)
            let node = TestNodeFactory.makeBrowseTreeNode(
                nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 100),
                displayName: "Sensor1"
            )
            mainVM.toggleFavorite(node)
            XCTAssertEqual(mainVM.favoriteNodes.count, 1)

            mainVM.toggleFavorite(node)
            XCTAssertTrue(mainVM.favoriteNodes.isEmpty)
        }
    }

    func test_toggleFavorite_multipleNodes() async throws {
        let defaults = try makeIsolatedDefaults()
        do {
            let mainVM = makeMainViewModel(defaults: defaults)
            let node1 = TestNodeFactory.makeBrowseTreeNode(
                nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 100),
                displayName: "Sensor1"
            )
            let node2 = TestNodeFactory.makeBrowseTreeNode(
                nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 200),
                displayName: "Sensor2"
            )
            mainVM.toggleFavorite(node1)
            mainVM.toggleFavorite(node2)
            XCTAssertEqual(mainVM.favoriteNodes.count, 2)
        }
    }

    // isFavorite

    func test_isFavorite_falseWhenNotAdded() async throws {
        let defaults = try makeIsolatedDefaults()
        do {
            let mainVM = makeMainViewModel(defaults: defaults)
            let node = TestNodeFactory.makeBrowseTreeNode()
            XCTAssertFalse(mainVM.isFavorite(node))
        }
    }

    func test_isFavorite_trueWhenAdded() async throws {
        let defaults = try makeIsolatedDefaults()
        do {
            let mainVM = makeMainViewModel(defaults: defaults)
            let node = TestNodeFactory.makeBrowseTreeNode(
                nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 42)
            )
            mainVM.toggleFavorite(node)
            XCTAssertTrue(mainVM.isFavorite(node))
        }
    }

    func test_isFavorite_matchesByNodeId() async throws {
        let defaults = try makeIsolatedDefaults()
        do {
            let mainVM = makeMainViewModel(defaults: defaults)
            let node1 = TestNodeFactory.makeBrowseTreeNode(
                nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 42),
                displayName: "Node A"
            )
            mainVM.toggleFavorite(node1)

            let node2 = TestNodeFactory.makeBrowseTreeNode(
                nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 42),
                displayName: "Node B"
            )
            XCTAssertTrue(mainVM.isFavorite(node2))
        }
    }

    // Persistence

    func test_saveFavorites_persistsToUserDefaults() async throws {
        let defaults = try makeIsolatedDefaults()
        do {
            let mainVM = makeMainViewModel(defaults: defaults)
            let node = TestNodeFactory.makeBrowseTreeNode(
                nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 42),
                displayName: "Persisted"
            )
            mainVM.toggleFavorite(node)
            XCTAssertNotNil(defaults.data(forKey: FavoritesViewModel.storageKey))
        }
    }

    func test_loadFavorites_restoresFromUserDefaults() async throws {
        let defaults = try makeIsolatedDefaults()
        do {
            let favorite = FavoriteNode(
                nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 42),
                displayName: "Saved",
                nodeClass: .variable,
                path: "Objects/Sensors/Saved"
            )
            defaults.set(try JSONEncoder().encode([favorite]), forKey: FavoritesViewModel.storageKey)

            let mainVM = makeMainViewModel(defaults: defaults)
            mainVM.favoritesVM.loadFavorites()
            XCTAssertEqual(mainVM.favoriteNodes.count, 1)
            XCTAssertEqual(mainVM.favoriteNodes.first?.displayName, "Saved")
        }
    }

    func test_loadFavorites_handlesEmptyData() async throws {
        let defaults = try makeIsolatedDefaults()
        do {
            let mainVM = makeMainViewModel(defaults: defaults)
            mainVM.favoritesVM.loadFavorites()
            XCTAssertTrue(mainVM.favoriteNodes.isEmpty)
        }
    }

    func test_loadFavorites_handlesCorruptData() async throws {
        let defaults = try makeIsolatedDefaults()
        do {
            defaults.set(Data([0xFF, 0xFE]), forKey: FavoritesViewModel.storageKey)
            let mainVM = makeMainViewModel(defaults: defaults)
            mainVM.favoritesVM.loadFavorites()
            XCTAssertTrue(mainVM.favoriteNodes.isEmpty)
        }
    }

    // Clear All

    /// Regression: clearing used to empty only the in-memory list, so the
    /// favorites reappeared after a relaunch.
    func test_clearAllFavorites_persistsEmptyList() async throws {
        let defaults = try makeIsolatedDefaults()
        do {
            let mainVM = makeMainViewModel(defaults: defaults)
            mainVM.toggleFavorite(TestNodeFactory.makeBrowseTreeNode(
                nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 1), displayName: "A"))
            mainVM.toggleFavorite(TestNodeFactory.makeBrowseTreeNode(
                nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 2), displayName: "B"))
            XCTAssertEqual(mainVM.favoriteNodes.count, 2)

            mainVM.favoritesVM.clearAllFavorites()
            XCTAssertTrue(mainVM.favoriteNodes.isEmpty)

            // Persisted state is empty, too ...
            let data = try XCTUnwrap(defaults.data(forKey: FavoritesViewModel.storageKey))
            let stored = try JSONDecoder().decode([FavoriteNode].self, from: data)
            XCTAssertTrue(stored.isEmpty)

            // ... so a fresh load ("relaunch") does not resurrect them.
            let relaunched = makeMainViewModel(defaults: defaults)
            relaunched.favoritesVM.loadFavorites()
            XCTAssertTrue(relaunched.favoriteNodes.isEmpty)
        }
    }

    // FavoriteNode Model

    func test_favoriteNode_codableRoundTrip() async throws {
        do {
            let original = TestNodeFactory.makeFavoriteNode(
                displayName: "Temperature",
                nodeClass: .variable,
                path: "Objects/Sensors/Temperature"
            )
            let data = try JSONEncoder().encode(original)
            let decoded = try JSONDecoder().decode(FavoriteNode.self, from: data)
            XCTAssertEqual(decoded.nodeId, original.nodeId)
            XCTAssertEqual(decoded.displayName, original.displayName)
            XCTAssertEqual(decoded.nodeClass, original.nodeClass)
            XCTAssertEqual(decoded.path, original.path)
        }
    }

    // Shared store, per server

    /// Regression: every connection kept and saved its own copy, so the
    /// connection that saved last overwrote the other's favorites.
    func test_twoConnections_shareOneStore_andFilterPerServer() async throws {
        let defaults = try makeIsolatedDefaults()
        let first = makeMainViewModel(defaults: defaults)
        let second = makeMainViewModel(defaults: defaults)
        first.serverUrl = "opc.tcp://line-a:4840"
        second.serverUrl = "opc.tcp://line-b:4840"
        let pump = TestNodeFactory.makeBrowseTreeNode(
            nodeId: OPCUANodeId(namespaceIndex: 2, stringId: "Pump"), displayName: "Pump")
        let valve = TestNodeFactory.makeBrowseTreeNode(
            nodeId: OPCUANodeId(namespaceIndex: 2, stringId: "Valve"), displayName: "Valve")

        first.toggleFavorite(pump)
        second.toggleFavorite(valve)

        XCTAssertTrue(first.favoritesVM.store === second.favoritesVM.store)
        XCTAssertEqual(first.favoritesVM.favorites.map(\.displayName), ["Pump"])
        XCTAssertEqual(second.favoritesVM.favorites.map(\.displayName), ["Valve"])
        XCTAssertFalse(second.isFavorite(pump), "Favorites of another server don't show")
        XCTAssertEqual(second.favoritesVM.otherServerFavorites.map(\.displayName), ["Pump"])

        // Both survive in the persisted list.
        let data = try XCTUnwrap(defaults.data(forKey: FavoritesViewModel.storageKey))
        let stored = try JSONDecoder().decode([StoredFavorite].self, from: data)
        XCTAssertEqual(Set(stored.map(\.displayName)), ["Pump", "Valve"])
        XCTAssertEqual(Set(stored.compactMap(\.serverKey)), ["opc.tcp://line-a:4840", "opc.tcp://line-b:4840"])

        // Clearing one server leaves the other.
        second.favoritesVM.clearAllFavorites()
        XCTAssertEqual(first.favoritesVM.favorites.count, 1)
        XCTAssertTrue(second.favoritesVM.favorites.isEmpty)
    }

    func test_removeSingleFavorite() async throws {
        let defaults = try makeIsolatedDefaults()
        let mainVM = makeMainViewModel(defaults: defaults)
        let a = TestNodeFactory.makeBrowseTreeNode(nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 1), displayName: "A")
        let b = TestNodeFactory.makeBrowseTreeNode(nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 2), displayName: "B")
        mainVM.toggleFavorite(a)
        mainVM.toggleFavorite(b)
        let favoriteA = try XCTUnwrap(mainVM.favoritesVM.favorites.first { $0.displayName == "A" })
        mainVM.favoritesVM.removeFavorite(favoriteA)
        XCTAssertEqual(mainVM.favoriteNodes.map(\.displayName), ["B"])
    }

    /// The namespace URI wins over the stored index (reordered namespace table).
    func test_storedFavorite_resolvesByNamespaceUri() {
        let favorite = StoredFavorite(nodeId: OPCUANodeId(namespaceIndex: 2, stringId: "Pump"), displayName: "Pump",
                                      nodeClass: .variable, path: "", serverKey: "urn:plant", serverName: nil,
                                      namespaceUri: "urn:plant:line")
        XCTAssertEqual(favorite.resolvedNodeId(namespaces: ["http://opcfoundation.org/UA/", "urn:x", "urn:y", "urn:plant:line"]),
                       OPCUANodeId(namespaceIndex: 3, stringId: "Pump"))
        XCTAssertNil(favorite.resolvedNodeId(namespaces: ["http://opcfoundation.org/UA/"]),
                     "Namespace missing on this server")
    }

    /// Entries from versions before 2.0 carry no server and stay that way:
    /// connecting to a server adopts nothing, older apps can still read the list.
    func test_legacyFavorites_stayUnassignedAndReadable() async throws {
        let defaults = isolatedDefaults()
        let legacy = FavoriteNode(nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 42), displayName: "Legacy",
                                  nodeClass: .variable, path: "Objects / Legacy")
        defaults.set(try JSONEncoder().encode([legacy]), forKey: FavoritesViewModel.storageKey)
        let mainVM = makeMainViewModel(defaults: defaults)
        mainVM.serverUrl = "opc.tcp://plant:4840"
        mainVM.namespaceArray = ["http://opcfoundation.org/UA/", "urn:a", "urn:plant:line"]
        mainVM.favoritesVM.loadFavorites()
        mainVM.favoritesVM.serverDidConnect()

        let store = mainVM.favoritesVM.store
        XCTAssertNil(store.entries.first?.serverKey)
        XCTAssertNil(store.entries.first?.namespaceUri)
        let data = try XCTUnwrap(defaults.data(forKey: FavoritesViewModel.storageKey))
        XCTAssertEqual(try JSONDecoder().decode([FavoriteNode].self, from: data).first?.displayName, "Legacy")
    }

    /// 1.x favorites of a PLC and of the simulation server: connecting to the
    /// simulation server first must not claim them all. Every one stays
    /// listed on both servers, the PLC's still opens with its own NodeId
    /// there, and none ends up under "Other Servers".
    func test_legacyFavorites_fromTwoServers_areNotClaimedByTheFirstServer() async throws {
        let defaults = isolatedDefaults()
        let legacy = [
            FavoriteNode(nodeId: OPCUANodeId(namespaceIndex: 2, stringId: "Pump"), displayName: "Pump",
                         nodeClass: .variable, path: "Objects / PLC / Pump"),
            FavoriteNode(nodeId: OPCUANodeId(namespaceIndex: 3, stringId: "Sim"), displayName: "Sim",
                         nodeClass: .variable, path: "Objects / Simulation / Sim"),
            FavoriteNode(nodeId: OPCUANodeId(namespaceIndex: 0, numericId: 2253), displayName: "Server",
                         nodeClass: .object, path: "Objects / Server"),
        ]
        defaults.set(try JSONEncoder().encode(legacy), forKey: FavoritesViewModel.storageKey)

        let simulation = makeMainViewModel(defaults: defaults)
        simulation.serverUrl = "opc.tcp://localhost:4841"
        simulation.namespaceArray = ["http://opcfoundation.org/UA/", "urn:sim:ns1", "urn:sim:ns2", "urn:sim:ns3"]
        simulation.favoritesVM.loadFavorites()
        simulation.favoritesVM.serverDidConnect()

        let plc = makeMainViewModel(defaults: defaults)
        plc.serverUrl = "opc.tcp://plc:4840"
        plc.namespaceArray = ["http://opcfoundation.org/UA/", "urn:plc:ns1", "urn:plc:line"]
        plc.favoritesVM.loadFavorites()
        plc.favoritesVM.serverDidConnect()

        XCTAssertTrue(simulation.favoritesVM.store.entries.allSatisfy { $0.serverKey == nil }, "Nothing adopted")
        XCTAssertEqual(simulation.favoritesVM.favorites.map(\.displayName), ["Pump", "Sim", "Server"])
        XCTAssertEqual(plc.favoritesVM.favorites.map(\.displayName), ["Pump", "Sim", "Server"])
        XCTAssertTrue(simulation.favoritesVM.otherServerFavorites.isEmpty)
        XCTAssertTrue(plc.favoritesVM.otherServerFavorites.isEmpty)
        let pump = try XCTUnwrap(plc.favoritesVM.favorites.first { $0.displayName == "Pump" })
        XCTAssertEqual(plc.favoritesVM.resolvedNodeId(of: pump), OPCUANodeId(namespaceIndex: 2, stringId: "Pump"))
        XCTAssertEqual(plc.favoriteNodes.count, 3)
    }

    /// The star of a legacy entry shows on the node and toggling it removes
    /// the entry instead of adding a duplicate.
    func test_legacyFavorite_showsStarAndTogglesOff() async throws {
        let defaults = isolatedDefaults()
        let nodeId = OPCUANodeId(namespaceIndex: 2, numericId: 42)
        let legacy = FavoriteNode(nodeId: nodeId, displayName: "Legacy", nodeClass: .variable, path: "")
        defaults.set(try JSONEncoder().encode([legacy]), forKey: FavoritesViewModel.storageKey)
        let mainVM = makeMainViewModel(defaults: defaults)
        mainVM.serverUrl = "opc.tcp://plant:4840"
        mainVM.favoritesVM.loadFavorites()

        let node = TestNodeFactory.makeBrowseTreeNode(nodeId: nodeId, displayName: "Legacy")
        XCTAssertTrue(mainVM.isFavorite(node))
        mainVM.toggleFavorite(node)
        XCTAssertTrue(mainVM.favoritesVM.store.entries.isEmpty)
        XCTAssertFalse(mainVM.isFavorite(node))
    }

    /// "Clear All" on one server removes that server's own favorites only:
    /// 1.x entries are shared by all servers and stay for the others.
    func test_clearAll_keepsLegacyFavoritesOfOtherServers() async throws {
        let defaults = isolatedDefaults()
        let legacy = FavoriteNode(nodeId: OPCUANodeId(namespaceIndex: 2, stringId: "Pump"), displayName: "Pump",
                                  nodeClass: .variable, path: "Objects / PLC / Pump")
        defaults.set(try JSONEncoder().encode([legacy]), forKey: FavoritesViewModel.storageKey)

        let simulation = makeMainViewModel(defaults: defaults)
        simulation.serverUrl = "opc.tcp://localhost:4841"
        simulation.favoritesVM.loadFavorites()
        simulation.toggleFavorite(TestNodeFactory.makeBrowseTreeNode(
            nodeId: OPCUANodeId(namespaceIndex: 2, stringId: "Sim"), displayName: "Sim"))
        XCTAssertEqual(simulation.favoritesVM.favorites.map(\.displayName), ["Pump", "Sim"])
        XCTAssertEqual(simulation.favoritesVM.clearableFavorites.map(\.displayName), ["Sim"])

        simulation.favoritesVM.clearAllFavorites()

        XCTAssertEqual(simulation.favoritesVM.store.entries.map(\.displayName), ["Pump"])
        XCTAssertTrue(simulation.favoritesVM.clearableFavorites.isEmpty)
        let plc = makeMainViewModel(defaults: defaults)
        plc.serverUrl = "opc.tcp://plc:4840"
        plc.favoritesVM.loadFavorites()
        XCTAssertEqual(plc.favoritesVM.favorites.map(\.displayName), ["Pump"])
    }

    func test_exportImport_skipsDuplicates() async throws {
        let defaults = try makeIsolatedDefaults()
        let mainVM = makeMainViewModel(defaults: defaults)
        mainVM.toggleFavorite(TestNodeFactory.makeBrowseTreeNode(
            nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 5), displayName: "Five"))
        let store = mainVM.favoritesVM.store
        let data = try store.exportData()
        XCTAssertEqual(try store.importData(data), 0, "Already present")
        store.replaceAll([])
        XCTAssertEqual(try store.importData(data), 1)
        XCTAssertEqual(store.entries.first?.displayName, "Five")
    }

    /// After the server reordered its namespace table the star still shows,
    /// toggling removes the entry instead of adding a duplicate, and the
    /// stored index follows the table on the next connect.
    func test_favorite_survivesNamespaceReorder() async throws {
        let defaults = try makeIsolatedDefaults()
        let mainVM = makeMainViewModel(defaults: defaults)
        mainVM.favoritesVM.store.replaceAll([])
        mainVM.namespaceArray = ["http://opcfoundation.org/UA/", "urn:a", "urn:b"]
        let before = TestNodeFactory.makeBrowseTreeNode(nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 7),
                                                        displayName: "Seven")
        mainVM.toggleFavorite(before)
        XCTAssertEqual(mainVM.favoritesVM.favorites.first?.namespaceUri, "urn:b")

        // urn:b moved to index 1.
        mainVM.namespaceArray = ["http://opcfoundation.org/UA/", "urn:b", "urn:a"]
        let after = TestNodeFactory.makeBrowseTreeNode(nodeId: OPCUANodeId(namespaceIndex: 1, numericId: 7),
                                                       displayName: "Seven")
        XCTAssertTrue(mainVM.isFavorite(after))
        XCTAssertFalse(mainVM.isFavorite(before), "ns=2 is urn:a now")

        mainVM.favoritesVM.serverDidConnect()
        XCTAssertEqual(mainVM.favoritesVM.favorites.first?.nodeId, after.nodeId, "Stored index refreshed")

        mainVM.toggleFavorite(after)
        XCTAssertTrue(mainVM.favoritesVM.favorites.isEmpty, "Toggle removed it, no duplicate added")
    }
}
