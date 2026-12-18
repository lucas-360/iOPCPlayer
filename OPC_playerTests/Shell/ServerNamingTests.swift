//
//  ServerNamingTests.swift
//  OPC_playerTests
//
//  Identical PLCs stay distinguishable: aliases per endpoint URL win,
//  equal names get host:port, recents show the last known name.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class ServerNamingTests: XCTestCase {
    /// A private, empty defaults domain per test (the real one stays untouched).
    private lazy var defaults: UserDefaults = isolatedDefaults()

    func test_resolve_aliasWins() {
        XCTAssertEqual(ServerNaming.resolve(base: "PLC_1", hostLabel: "10.0.0.1:4840", alias: "Press 3",
                                            peerNames: ["PLC_1"]), "Press 3")
    }

    func test_resolve_duplicateNamesGetHostAndPort() {
        XCTAssertEqual(ServerNaming.resolve(base: "PLC_1", hostLabel: "10.0.0.1:4840", alias: nil,
                                            peerNames: ["PLC_1", "Other"]), "PLC_1 (10.0.0.1:4840)")
        XCTAssertEqual(ServerNaming.resolve(base: "PLC_1", hostLabel: "10.0.0.1:4840", alias: nil,
                                            peerNames: ["Other"]), "PLC_1")
        // Not connected: the name already is host:port.
        XCTAssertEqual(ServerNaming.resolve(base: "10.0.0.1:4840", hostLabel: "10.0.0.1:4840", alias: nil,
                                            peerNames: ["10.0.0.1:4840"]), "10.0.0.1:4840")
    }

    func test_aliasStore_normalizesUrlsAndPersists() {
        let store = ServerAliasStore(defaults: defaults)
        store.setAlias("  Line 2  ", for: "opc.tcp://PLC.local:4840/")
        XCTAssertEqual(store.alias(for: "opc.tcp://plc.local:4840"), "Line 2")
        XCTAssertEqual(ServerAliasStore(defaults: defaults).alias(for: "opc.tcp://plc.local:4840"), "Line 2",
                       "Kept across launches")
        store.setAlias("", for: "opc.tcp://plc.local:4840")
        XCTAssertNil(store.alias(for: "opc.tcp://plc.local:4840"))
    }

    func test_recentTitle_usesKnownNameAndHost() {
        let store = ServerAliasStore(defaults: defaults)
        XCTAssertEqual(ServerNaming.recentTitle(for: "opc.tcp://10.0.0.5:4840", aliases: store), "opc.tcp://10.0.0.5:4840")
        store.rememberName("SIMATIC S7-1500", for: "opc.tcp://10.0.0.5:4840")
        XCTAssertEqual(ServerNaming.recentTitle(for: "opc.tcp://10.0.0.5:4840", aliases: store),
                       "SIMATIC S7-1500 (10.0.0.5:4840)")
        store.setAlias("Press 3", for: "opc.tcp://10.0.0.5:4840")
        XCTAssertEqual(ServerNaming.recentTitle(for: "opc.tcp://10.0.0.5:4840", aliases: store), "Press 3 (10.0.0.5:4840)")
    }

    func test_withHost_addsTheHostOnlyOnce() {
        XCTAssertEqual(ServerNaming.withHost("Press 3", hostLabel: "10.0.0.5:4840"), "Press 3 (10.0.0.5:4840)")
        XCTAssertEqual(ServerNaming.withHost("PLC_1 (10.0.0.5:4840)", hostLabel: "10.0.0.5:4840"),
                       "PLC_1 (10.0.0.5:4840)", "A duplicate name already carries the host")
        XCTAssertEqual(ServerNaming.withHost("10.0.0.5:4840", hostLabel: "10.0.0.5:4840"), "10.0.0.5:4840")
        XCTAssertEqual(ServerNaming.withHost("Press 3", hostLabel: ""), "Press 3")
    }

    func test_displayName_ofTwoViewModelsWithTheSameUrl() {
        let store = ServerAliasStore(defaults: defaults)
        let a = TestEnvironment.mainViewModel()
        let b = TestEnvironment.mainViewModel()
        a.serverUrl = "opc.tcp://10.0.0.1:4840"
        b.serverUrl = "opc.tcp://10.0.0.2:4840"
        // Not connected: host:port names differ already.
        XCTAssertEqual(ServerNaming.displayName(for: a, among: [a, b], aliases: store), "10.0.0.1:4840")
        store.setAlias("Press 1", for: a.serverUrl)
        XCTAssertEqual(ServerNaming.displayName(for: a, among: [a, b], aliases: store), "Press 1")
    }
}
