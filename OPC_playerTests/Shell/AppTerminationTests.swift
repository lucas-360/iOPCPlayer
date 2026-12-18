//
//  AppTerminationTests.swift
//  OPC_playerTests
//
//  Orderly quit: the cleanup runs with a timeout (a hung server cannot keep
//  the app alive) and closes every session, also of background connections,
//  using the in-process simulation server on a free port.
//  Author: Lucas Abdulwahed
//

import Darwin
import XCTest
@testable import OPC_player

@MainActor
final class AppTerminationTests: XCTestCase {

    func test_runWithTimeout_returnsWhenWorkFinishes() async {
        let finished = await AppDelegate.runWithTimeout(.seconds(2)) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(finished)
    }

    func test_runWithTimeout_givesUpAfterTheTimeout() async {
        let start = ContinuousClock.now
        let finished = await AppDelegate.runWithTimeout(.milliseconds(100)) {
            try? await Task.sleep(for: .seconds(5))
        }
        XCTAssertFalse(finished)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
    }

    func test_closeEverything_withoutConnections_isQuick() async {
        let pool = TestEnvironment.pool()
        let start = ContinuousClock.now
        await AppDelegate.closeEverything(pool: pool)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
    }

    func test_closeEverything_disconnectsAllConnections() async throws {
        let server = OPCUASimulationServer()
        let port = try TestEnvironment.startOnFreePort(server)
        defer { server.stop() }

        // Isolated settings: recording is off, nothing reaches the real history.
        let pool = TestEnvironment.pool()
        let navigation = TestEnvironment.navigationState()
        let config = TestEnvironment.plainConfiguration

        let first = pool.activeViewModel
        XCTAssertFalse(first.opcuaService.persistToDatabase)
        try await first.opcuaService.connect(to: "opc.tcp://localhost:\(port)", configuration: config)
        let second = TestEnvironment.addConnection(to: pool, navigationState: navigation).viewModel
        XCTAssertFalse(second.opcuaService.persistToDatabase)
        try await second.opcuaService.connect(to: "opc.tcp://localhost:\(port)", configuration: config)
        XCTAssertTrue(first.opcuaService.hasClient && second.opcuaService.hasClient)

        let start = ContinuousClock.now
        await AppDelegate.closeEverything(pool: pool)
        XCTAssertFalse(first.opcuaService.hasClient)
        XCTAssertFalse(second.opcuaService.hasClient, "Background connections close too")
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
    }
}
