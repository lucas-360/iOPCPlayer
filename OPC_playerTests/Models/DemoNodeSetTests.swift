//
//  DemoNodeSetTests.swift
//  OPC_playerTests
//
//  Guards the built-in demo model and that the simulation server actually loads
//  it: Load Demo Model must put the demo nodes into the server.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

final class DemoNodeSetTests: XCTestCase {

    @MainActor
    func test_demoNodeSet_hasDeviceAndVariables() {
        let set = EditableNodeSet.demo()

        XCTAssertEqual(set.nodes.count, 7)

        let objects = set.nodes.filter { $0.nodeClass == .object }
        let variables = set.nodes.filter { $0.nodeClass == .variable }
        XCTAssertEqual(objects.count, 2, "Demo has the DemoDevice object and its alarm")
        XCTAssertEqual(variables.count, 5, "Demo exposes five sample variables")
        XCTAssertTrue(set.nodes.contains { $0.references.contains { $0.targetNodeId == "i=2915" } },
                      "The alarm is an AlarmConditionType instance")
        XCTAssertTrue(variables.contains { $0.historizing }, "Temperature keeps a history")

        for variable in variables {
            XCTAssertFalse(variable.parentNodeId.isEmpty, "Variable needs a parent for placement")
            XCTAssertFalse(variable.dataType.isEmpty, "Variable needs a data type")
            XCTAssertTrue(
                variable.references.contains { $0.referenceType == "HasTypeDefinition" && $0.isForward },
                "Variable needs a forward HasTypeDefinition reference"
            )
            XCTAssertTrue(
                variable.references.contains { $0.referenceType == "HasComponent" && !$0.isForward },
                "Variable needs an inverse HasComponent reference to its parent"
            )
        }
    }

    /// The descriptions promise what the simulation produces.
    @MainActor
    func test_demoDescriptions_matchTheSimulation() {
        let set = EditableNodeSet.demo()
        let sine = set.nodes.first { $0.displayName == "Sine" }
        XCTAssertEqual(sine?.value, "0", "A sine around 0 swings between -1 and 1")
        XCTAssertTrue(sine?.nodeDescription.contains("-1 and 1") ?? false)
        let temperature = set.nodes.first { $0.displayName == "Temperature" }
        XCTAssertTrue(temperature?.nodeDescription.contains("21") ?? false)
        let counter = set.nodes.first { $0.displayName == "Counter" }
        XCTAssertTrue(counter?.nodeDescription.contains("tick") ?? false)
    }

    @MainActor
    func test_simulationServer_loadsAllDemoNodes() async {
        let service = SimulationServerService(defaults: isolatedDefaults(), persistsSecrets: false)
        await service.load(.demo(), source: .demo, name: "Demo")
        XCTAssertEqual(
            service.loadedNodeCount, 7,
            "Loading the demo model must add every node so the action has a visible effect"
        )
        XCTAssertEqual(service.loadedModel?.source, .demo)
        XCTAssertTrue(service.loadFailures.isEmpty, service.loadFailures.map(\.line).joined(separator: "\n"))
    }
}
