//
//  SimulationAlarmEventTests.swift
//  OPC_playerTests
//
//  Alarm events of the simulation server's demo model as the app's client
//  receives them: a real Time, the alarm's own message, and no "(null)" for
//  events without a message (condition refresh).
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class SimulationAlarmEventTests: XCTestCase {

    private var simulation: SimulationServerService?
    private var client: OPCUAService?

    override func tearDown() async throws {
        await client?.disconnect()
        await simulation?.stop()
        client = nil
        simulation = nil
        try await super.tearDown()
    }

    func test_demoAlarm_activationCarriesTimeAndItsOwnMessage() async throws {
        let simulation = SimulationServerService(defaults: isolatedDefaults(), persistsSecrets: false)
        self.simulation = simulation
        simulation.port = TestEnvironment.freePort()
        simulation.simulationInterval = 100
        simulation.simulateEvents = true
        await simulation.load(.demo(), source: .demo, name: "Demo")
        await simulation.start()
        XCTAssertTrue(simulation.isRunning, simulation.lastError ?? "")

        let client = TestEnvironment.service()
        self.client = client
        client.persistToDatabase = false
        try await client.connect(to: simulation.endpointURL, configuration: TestEnvironment.plainConfiguration)
        let subscription = try await client.createSubscription(publishingInterval: 200)
        _ = try await client.createEventMonitor(nodeId: .server, subscriptionId: subscription)

        // The first alarm activates a third of its 15 s phase after the load.
        let deadline = Date().addingTimeInterval(15)
        var alarm: OPCUAEvent?
        while alarm == nil && Date() < deadline {
            alarm = client.recentEvents.first { $0.message.hasPrefix("Simulated alarm") }
            try await Task.sleep(for: .milliseconds(200))
        }
        let event = try XCTUnwrap(alarm, "No alarm event; got \(client.recentEvents.map(\.message))")
        XCTAssertEqual(event.message, "Simulated alarm is active")
        XCTAssertLessThan(abs(event.timestamp.timeIntervalSinceNow), 30, "Time of the transition, not 1601")
        XCTAssertFalse(client.recentEvents.contains { $0.message.contains("severity has") },
                       "The alarm keeps its own message")

        // Refresh start and end carry no message: shown empty, not "(null)".
        try await client.conditionRefresh(subscriptionId: subscription)
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertFalse(client.recentEvents.contains { $0.message == "(null)" },
                       "\(client.recentEvents.map(\.message))")
        XCTAssertFalse(client.recentEvents.contains { $0.eventType == "(null)" })
        XCTAssertFalse(client.recentEvents.contains { abs($0.timestamp.timeIntervalSinceNow) > 3600 },
                       "No event dated far from now")
    }
}
