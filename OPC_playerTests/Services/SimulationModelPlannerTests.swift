//
//  SimulationModelPlannerTests.swift
//  OPC_playerTests
//
//  Load plan of the embedded simulation server: order, placement, method
//  arguments, simulation flags, values and the helpers of the service.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

final class SimulationModelPlannerTests: XCTestCase {

    // Helpers

    private typealias Node = SimModelSnapshot.Node
    private typealias Ref = SimModelSnapshot.Reference

    private func snapshot(_ nodes: [Node], namespaces: [String] = ["http://opcfoundation.org/UA/", "urn:test"],
                          aliases: [String: String] = [:]) -> SimModelSnapshot {
        SimModelSnapshot(name: "Test", nodes: nodes, aliases: aliases, namespaceUris: namespaces,
                         requiredModelUris: [], standardNames: ["Double": "i=11", "Int32": "i=6", "String": "i=12"])
    }

    private func order(_ plan: SimLoadPlan) -> [String] {
        plan.nodes.map { $0.nodeId.toString() }
    }

    // Load order

    func test_subtypeBeforeSupertypeInFile_loadsSupertypeFirst() {
        let sub = Node(nodeId: "ns=1;i=2", browseName: "1:SubType", displayName: "SubType", nodeClass: .objectType,
                       references: [Ref(type: "HasSubtype", isForward: false, target: "ns=1;i=1")])
        let base = Node(nodeId: "ns=1;i=1", browseName: "1:BaseType", displayName: "BaseType", nodeClass: .objectType,
                        references: [Ref(type: "HasSubtype", isForward: false, target: "i=58")])
        let plan = SimModelPlanner.plan(snapshot([sub, base]))
        XCTAssertEqual(order(plan), ["ns=1;i=1", "ns=1;i=2"])
        XCTAssertEqual(plan.nodes[1].parent, OPCUANodeId(namespaceIndex: 1, numericId: 1))
        // The supertype is set on creation, not replayed as a second reference.
        XCTAssertFalse(plan.references.contains { $0.type == SimModelPlanner.hasSubtype })
    }

    func test_typeSupertype_followsInverseHasSubtype_notAStaleParentNodeId() {
        let base = Node(nodeId: "ns=1;i=1", browseName: "1:BaseType", displayName: "BaseType", nodeClass: .objectType,
                        references: [Ref(type: "HasSubtype", isForward: false, target: "i=58")])
        let sub = Node(nodeId: "ns=1;i=2", browseName: "1:SubType", displayName: "SubType", nodeClass: .objectType,
                       parentNodeId: "i=58",
                       references: [Ref(type: "HasSubtype", isForward: false, target: "ns=1;i=1")])
        let legacy = Node(nodeId: "ns=1;i=3", browseName: "1:LegacyType", displayName: "LegacyType",
                          nodeClass: .objectType, parentNodeId: "ns=1;i=1")
        let plan = SimModelPlanner.plan(snapshot([base, sub, legacy]))
        let parents = Dictionary(uniqueKeysWithValues: plan.nodes.map { ($0.nodeId.toString(), $0.parent) })
        XCTAssertEqual(parents["ns=1;i=2"], OPCUANodeId(namespaceIndex: 1, numericId: 1), "HasSubtype wins")
        XCTAssertEqual(parents["ns=1;i=3"], OPCUANodeId(namespaceIndex: 1, numericId: 1), "ParentNodeId as fallback")
    }

    func test_childBeforeParentInFile_loadsParentFirst() {
        let child = Node(nodeId: "ns=1;i=11", browseName: "1:Child", displayName: "Child", nodeClass: .object,
                         references: [Ref(type: "HasComponent", isForward: false, target: "ns=1;i=10")])
        let parent = Node(nodeId: "ns=1;i=10", browseName: "1:Parent", displayName: "Parent", nodeClass: .object,
                          references: [Ref(type: "Organizes", isForward: false, target: "i=85")])
        let plan = SimModelPlanner.plan(snapshot([child, parent]))
        XCTAssertEqual(order(plan), ["ns=1;i=10", "ns=1;i=11"])
    }

    func test_cycle_keepsEveryNodeAndCountsIt() {
        let a = Node(nodeId: "ns=1;i=1", browseName: "1:A", displayName: "A", nodeClass: .object, parentNodeId: "ns=1;i=2")
        let b = Node(nodeId: "ns=1;i=2", browseName: "1:B", displayName: "B", nodeClass: .object, parentNodeId: "ns=1;i=1")
        let plan = SimModelPlanner.plan(snapshot([a, b]))
        XCTAssertEqual(Set(order(plan)), ["ns=1;i=1", "ns=1;i=2"])
        XCTAssertGreaterThan(plan.cycleCount, 0)
    }

    // Placement

    func test_topLevelWithInverseOrganizes_isOrganizedByObjects() {
        let node = Node(nodeId: "ns=1;i=5", browseName: "1:Plant", displayName: "Plant", nodeClass: .object,
                        references: [Ref(type: "Organizes", isForward: false, target: "i=85")])
        let plan = SimModelPlanner.plan(snapshot([node]))
        XCTAssertEqual(plan.nodes[0].parent, OPCUANodeId(numericId: 85))
        XCTAssertEqual(plan.nodes[0].referenceToParent, OPCUANodeId(numericId: 35))
    }

    func test_variableWithInverseHasComponent_hangsBelowObject() {
        let object = Node(nodeId: "ns=1;i=5", browseName: "1:Pump", displayName: "Pump", nodeClass: .object)
        let variable = Node(nodeId: "ns=1;i=6", browseName: "1:Speed", displayName: "Speed", nodeClass: .variable,
                            dataType: "Double", references: [Ref(type: "HasComponent", isForward: false, target: "ns=1;i=5")])
        let plan = SimModelPlanner.plan(snapshot([object, variable]))
        let speed = plan.nodes.first { $0.browseName == "Speed" }
        XCTAssertEqual(speed?.parent, OPCUANodeId(namespaceIndex: 1, numericId: 5))
        XCTAssertEqual(speed?.referenceToParent, SimModelPlanner.hasComponent)
    }

    func test_childOnlyReferencedByParentForward_isFound() {
        let object = Node(nodeId: "ns=1;i=5", browseName: "1:Pump", displayName: "Pump", nodeClass: .object,
                          references: [Ref(type: "HasProperty", isForward: true, target: "ns=1;i=6")])
        let property = Node(nodeId: "ns=1;i=6", browseName: "1:Serial", displayName: "Serial", nodeClass: .variable,
                            dataType: "String")
        let plan = SimModelPlanner.plan(snapshot([property, object]))
        XCTAssertEqual(order(plan), ["ns=1;i=5", "ns=1;i=6"])
        XCTAssertEqual(plan.nodes[1].parent, OPCUANodeId(namespaceIndex: 1, numericId: 5))
        XCTAssertEqual(plan.nodes[1].referenceToParent, SimModelPlanner.hasProperty)
        XCTAssertFalse(plan.nodes[1].simulate, "Properties keep their value")
    }

    func test_encodingObject_getsNoParent() {
        let encoding = Node(nodeId: "ns=1;i=7", browseName: "Default Binary", displayName: "Default Binary",
                            nodeClass: .object,
                            references: [Ref(type: "HasEncoding", isForward: false, target: "ns=1;i=3000"),
                                         Ref(type: "HasTypeDefinition", isForward: true, target: "i=76")])
        let plan = SimModelPlanner.plan(snapshot([encoding]))
        XCTAssertTrue(plan.nodes[0].noParent)
        XCTAssertNil(plan.nodes[0].parent)
    }

    // Methods

    func test_methodArgumentProperty_isFilteredAndKeepsItsNodeId() {
        var method = Node(nodeId: "ns=1;i=20", browseName: "1:Start", displayName: "Start", nodeClass: .method,
                          parentNodeId: "ns=1;i=5")
        method.inputArguments = [SimModelSnapshot.Argument(name: "Speed", dataType: "Double", valueRank: -1, description: "")]
        let object = Node(nodeId: "ns=1;i=5", browseName: "1:Pump", displayName: "Pump", nodeClass: .object)
        let args = Node(nodeId: "ns=1;i=21", browseName: "InputArguments", displayName: "InputArguments",
                        nodeClass: .variable, parentNodeId: "ns=1;i=20",
                        references: [Ref(type: "HasProperty", isForward: false, target: "ns=1;i=20")])
        let plan = SimModelPlanner.plan(snapshot([args, method, object]))
        XCTAssertFalse(order(plan).contains("ns=1;i=21"), "The server creates the argument property itself")
        let start = plan.nodes.first { $0.browseName == "Start" }
        XCTAssertEqual(start?.inputArgumentsNodeId, OPCUANodeId(namespaceIndex: 1, numericId: 21))
        XCTAssertEqual(start?.inputArguments.first?.dataType, OPCUANodeId(numericId: 11))
    }

    func test_argumentPropertyWithoutSignature_isLoadedAfterTheMethod() {
        let method = Node(nodeId: "ns=1;i=20", browseName: "1:Start", displayName: "Start", nodeClass: .method)
        let args = Node(nodeId: "ns=1;i=21", browseName: "InputArguments", displayName: "InputArguments",
                        nodeClass: .variable, parentNodeId: "ns=1;i=20")
        let plan = SimModelPlanner.plan(snapshot([args, method]))
        XCTAssertEqual(order(plan), ["ns=1;i=20", "ns=1;i=21"])
    }

    // Simulation flags and names

    func test_instanceDeclarations_areNotSimulated() {
        let type = Node(nodeId: "ns=1;i=1", browseName: "1:PumpType", displayName: "PumpType", nodeClass: .objectType)
        let declaration = Node(nodeId: "ns=1;i=2", browseName: "1:Speed", displayName: "Speed", nodeClass: .variable,
                               parentNodeId: "ns=1;i=1", dataType: "Double")
        let instance = Node(nodeId: "ns=1;i=3", browseName: "1:Level", displayName: "Level", nodeClass: .variable,
                            dataType: "Double")
        let plan = SimModelPlanner.plan(snapshot([type, declaration, instance]))
        XCTAssertEqual(plan.nodes.first { $0.browseName == "Speed" }?.simulate, false)
        XCTAssertEqual(plan.nodes.first { $0.browseName == "Level" }?.simulate, true)
    }

    func test_browseNameWithoutPrefix_standardDeclarationsStayInNamespaceZero() {
        XCTAssertEqual(SimModelPlanner.splitBrowseName("EURange").namespace, 0)
        XCTAssertEqual(SimModelPlanner.splitBrowseName("EURange", nodeNamespace: 1).namespace, 0)
        XCTAssertEqual(SimModelPlanner.splitBrowseName("InputArguments", nodeNamespace: 2).namespace, 0)
        XCTAssertEqual(SimModelPlanner.splitBrowseName("2:Motor").namespace, 2)
        XCTAssertEqual(SimModelPlanner.splitBrowseName("2:Motor").name, "Motor")
    }

    func test_browseNameWithoutPrefix_followsNodeIdNamespace() {
        // Nodes from the editor's wizard: ns=1;s=Temperature with BrowseName "Temperature".
        XCTAssertEqual(SimModelPlanner.splitBrowseName("Temperature", nodeNamespace: 1).namespace, 1)
        XCTAssertEqual(SimModelPlanner.splitBrowseName("Temperature", nodeNamespace: 0).namespace, 0)
        let node = Node(nodeId: "ns=1;s=Temperature", browseName: "Temperature", displayName: "Temperature",
                        nodeClass: .variable, dataType: "Double")
        let plan = SimModelPlanner.plan(snapshot([node]))
        XCTAssertEqual(plan.nodes.first { $0.browseName == "Temperature" }?.browseNamespace, 1)
    }

    func test_namespaceTable_getsOpcUaAtIndexZero() {
        XCTAssertEqual(SimModelSnapshot.normalizedNamespaceTable(["urn:a", "urn:b"]),
                       ["http://opcfoundation.org/UA/", "urn:a", "urn:b"])
        XCTAssertEqual(SimModelSnapshot.normalizedNamespaceTable(["http://opcfoundation.org/UA/", "urn:a"]),
                       ["http://opcfoundation.org/UA/", "urn:a"])
    }

    // References

    func test_modellingRule_becomesReference_andUnknownTypesAreReported() {
        var node = Node(nodeId: "ns=1;i=2", browseName: "1:Speed", displayName: "Speed", nodeClass: .variable,
                        parentNodeId: "ns=1;i=1",
                        references: [Ref(type: "Controls2", isForward: true, target: "ns=1;i=9"),
                                     Ref(type: "MyRef", isForward: true, target: "ns=1;i=9")])
        node.modellingRule = 78
        let type = Node(nodeId: "ns=1;i=1", browseName: "1:PumpType", displayName: "PumpType", nodeClass: .objectType)
        let plan = SimModelPlanner.plan(snapshot([type, node], aliases: ["MyRef": "ns=1;i=4000"]))
        XCTAssertTrue(plan.references.contains {
            $0.type == SimModelPlanner.hasModellingRule && $0.target == OPCUANodeId(numericId: 78)
        })
        XCTAssertTrue(plan.references.contains { $0.type == OPCUANodeId(namespaceIndex: 1, numericId: 4000) },
                      "Aliases resolve custom reference types")
        XCTAssertEqual(plan.failures.count, 1)
        XCTAssertEqual(plan.failures.first?.referenceType, "Controls2")
    }

    func test_loadMessages_nameTheOffendingValue() {
        let speed = Node(nodeId: "ns=1;i=2", browseName: "1:Speed", displayName: "Speed", nodeClass: .variable,
                         parentNodeId: "ns=1;i=1", dataType: "NoSuchType",
                         references: [Ref(type: "Controls2", isForward: true, target: "ns=1;i=1"),
                                      Ref(type: "Organizes", isForward: true, target: "nonsense")])
        let owner = Node(nodeId: "ns=1;i=1", browseName: "1:Owner", displayName: "Owner", nodeClass: .object)
        let plan = SimModelPlanner.plan(snapshot([owner, speed]))
        XCTAssertTrue(plan.failures.contains { $0.message.contains("Controls2") })
        XCTAssertTrue(plan.failures.contains { $0.message.contains("nonsense") })
        XCTAssertTrue(plan.warnings.contains { $0.contains("ns=1;i=2") && $0.contains("NoSuchType") })

        let a = Node(nodeId: "ns=1;i=1", browseName: "1:A", displayName: "A", nodeClass: .object, parentNodeId: "ns=1;i=2")
        let b = Node(nodeId: "ns=1;i=2", browseName: "1:B", displayName: "B", nodeClass: .object, parentNodeId: "ns=1;i=1")
        let cyclic = SimModelPlanner.plan(snapshot([a, b]))
        XCTAssertTrue(cyclic.warnings.contains { $0.contains("\(cyclic.cycleCount)") })
    }

    func test_missingNamespace_isReported() {
        let node = Node(nodeId: "ns=1;i=2", browseName: "1:Robot", displayName: "Robot", nodeClass: .object,
                        references: [Ref(type: "HasTypeDefinition", isForward: true, target: "ns=2;i=1001")])
        let plan = SimModelPlanner.plan(snapshot([node], namespaces: ["http://opcfoundation.org/UA/", "urn:robot",
                                                                      "http://opcfoundation.org/UA/DI/"]))
        XCTAssertEqual(plan.missingNamespaces, ["http://opcfoundation.org/UA/DI/"])
    }

    // Values

    func test_values_arraysScalarsAndNodeIdLists() {
        XCTAssertEqual(SimModelPlanner.value(from: "1, 2, 3", dataType: OPCUANodeId(numericId: 6), valueRank: 1),
                       .array(["1", "2", "3"]))
        XCTAssertEqual(SimModelPlanner.value(from: "ns=1;i=5, i=85", dataType: OPCUANodeId(numericId: 17), valueRank: 1),
                       .array(["ns=1;i=5", "i=85"]))
        XCTAssertEqual(SimModelPlanner.value(from: "\"a, b\", c", dataType: OPCUANodeId(numericId: 12), valueRank: 1),
                       .array(["a, b", "c"]))
        XCTAssertEqual(SimModelPlanner.value(from: "2.5", dataType: OPCUANodeId(numericId: 11), valueRank: -1),
                       .double(2.5))
        XCTAssertEqual(SimModelPlanner.value(from: "4", dataType: OPCUANodeId(numericId: 6), valueRank: -2),
                       .int(4, builtin: 6))
        XCTAssertEqual(SimModelPlanner.value(from: "4, 5", dataType: OPCUANodeId(numericId: 6), valueRank: -3),
                       .array(["4", "5"]))
        XCTAssertEqual(SimModelPlanner.value(from: "0..100", dataType: OPCUANodeId(numericId: 884), valueRank: -1),
                       .text("0..100"))
        XCTAssertNil(SimModelPlanner.value(from: "abc", dataType: OPCUANodeId(numericId: 6), valueRank: -1))
    }

    func test_enumDataType_synthesizesPropertyOnlyWithoutModeledOne() {
        var enumType = Node(nodeId: "ns=1;i=30", browseName: "1:PumpState", displayName: "PumpState", nodeClass: .dataType,
                            references: [Ref(type: "HasSubtype", isForward: false, target: "i=29")])
        enumType.enumValues = [.init(name: "Off", value: 0, description: ""), .init(name: "On", value: 1, description: "")]
        var plan = SimModelPlanner.plan(snapshot([enumType]))
        XCTAssertEqual(plan.nodes[0].synthesizeEnumProperty, true)
        let strings = Node(nodeId: "ns=1;i=31", browseName: "EnumStrings", displayName: "EnumStrings",
                           nodeClass: .variable, parentNodeId: "ns=1;i=30")
        plan = SimModelPlanner.plan(snapshot([enumType, strings]))
        XCTAssertEqual(plan.nodes.first { $0.nodeClass == .dataType }?.synthesizeEnumProperty, false)
    }

    // Service helpers

    func test_validatedPort() {
        XCTAssertEqual(SimulationServerService.validatedPort("4841"), 4841)
        XCTAssertEqual(SimulationServerService.validatedPort(" 4841 "), 4841)
        XCTAssertNil(SimulationServerService.validatedPort("48a0"))
        XCTAssertNil(SimulationServerService.validatedPort("80"))
        XCTAssertNil(SimulationServerService.validatedPort("99999"))
        XCTAssertNil(SimulationServerService.validatedPort(""))
    }

    func test_parseFieldList() {
        let fields = SimulationServerService.parseFieldList("Temperature:Float, Running : boolean")
        XCTAssertEqual(fields?.map(\.name), ["Temperature", "Running"])
        XCTAssertEqual(fields?.map(\.builtinType), [10, 1])
        XCTAssertNil(SimulationServerService.parseFieldList("Temperature:Quaternion"))
        XCTAssertEqual(SimulationServerService.parseFieldList("")?.count, 0)
    }

    func test_pubSubIdentifiers_validation() {
        var ids = SimPubSubIdentifiers()
        XCTAssertNil(ids.validationError)
        ids.kind = .byte
        ids.publisherId = "300"
        XCTAssertNotNil(ids.validationError)
        ids.kind = .string
        ids.publisherId = "line-1"
        XCTAssertNil(ids.validationError)
        ids.writerGroupId = 70_000
        XCTAssertNotNil(ids.validationError)
    }

    func test_modelStatus() {
        let loaded = SimLoadedModelInfo(name: "Plant", source: .editor, nodeCount: 3, loadedAt: Date(), fingerprint: 42)
        XCTAssertEqual(SimulationServerService.modelStatus(loaded: nil, editorName: "Plant", editorFingerprint: 42), .nothingLoaded)
        XCTAssertEqual(SimulationServerService.modelStatus(loaded: loaded, editorName: "Plant", editorFingerprint: 42), .current)
        XCTAssertEqual(SimulationServerService.modelStatus(loaded: loaded, editorName: "Plant", editorFingerprint: 7), .editorChanged)
        XCTAssertEqual(SimulationServerService.modelStatus(loaded: loaded, editorName: "Other", editorFingerprint: 42), .otherModel)
        let demo = SimLoadedModelInfo(name: "Plant", source: .demo, nodeCount: 3, loadedAt: Date(), fingerprint: 42)
        XCTAssertEqual(SimulationServerService.modelStatus(loaded: demo, editorName: "Plant", editorFingerprint: 42), .otherModel)
    }

    func test_sameLocalEndpoint() {
        XCTAssertTrue(SimulationServerView.isSameLocalEndpoint("opc.tcp://localhost:4841", "opc.tcp://127.0.0.1:4841"))
        XCTAssertFalse(SimulationServerView.isSameLocalEndpoint("opc.tcp://localhost:4841", "opc.tcp://localhost:4840"))
        XCTAssertFalse(SimulationServerView.isSameLocalEndpoint("opc.tcp://plc.example:4841", "opc.tcp://localhost:4841"))
    }

    @MainActor
    func test_fingerprint_changesWithTheModel() {
        let set = EditableNodeSet.demo()
        let before = SimModelSnapshot(set).fingerprint
        XCTAssertEqual(before, SimModelSnapshot(set).fingerprint)
        set.nodes[1].value = "5"
        XCTAssertNotEqual(before, SimModelSnapshot(set).fingerprint)
    }

    // Event simulation choices

    func test_eventChoices_offerModelEventTypesAndObjectsBelowObjects() {
        let eventType = Node(nodeId: "ns=1;i=10", browseName: "1:OverheatEventType", displayName: "OverheatEventType",
                             nodeClass: .objectType,
                             references: [Ref(type: "HasSubtype", isForward: false, target: "i=2041")])
        let subEvent = Node(nodeId: "ns=1;i=11", browseName: "1:HardOverheatEventType", displayName: "HardOverheatEventType",
                            nodeClass: .objectType,
                            references: [Ref(type: "HasSubtype", isForward: false, target: "ns=1;i=10")])
        let deviceType = Node(nodeId: "ns=1;i=12", browseName: "1:PumpType", displayName: "PumpType", nodeClass: .objectType,
                              references: [Ref(type: "HasSubtype", isForward: false, target: "i=58")])
        let declaration = Node(nodeId: "ns=1;i=13", browseName: "1:Motor", displayName: "Motor", nodeClass: .object,
                               parentNodeId: "ns=1;i=12")
        let pump = Node(nodeId: "ns=1;i=20", browseName: "1:Pump", displayName: "Pump", nodeClass: .object,
                        references: [Ref(type: "Organizes", isForward: false, target: "i=85")])
        let motor = Node(nodeId: "ns=1;i=21", browseName: "1:Motor", displayName: "Motor", nodeClass: .object,
                         parentNodeId: "ns=1;i=20")
        let plan = SimModelPlanner.plan(snapshot([eventType, subEvent, deviceType, declaration, pump, motor]))
        let choices = SimModelPlanner.eventChoices(plan)
        XCTAssertEqual(Set(choices.types.map(\.nodeId)), ["ns=1;i=10", "ns=1;i=11"])
        XCTAssertEqual(Set(choices.sources.map(\.nodeId)), ["ns=1;i=20", "ns=1;i=21"],
                       "Instance declarations below a type are no event sources")
    }

    // Structured DataTypes

    func test_structureFields_andDefaultBinaryEncoding_arePlanned() {
        let type = Node(nodeId: "ns=1;i=30", browseName: "1:Setpoint", displayName: "Setpoint", nodeClass: .dataType,
                        references: [Ref(type: "HasSubtype", isForward: false, target: "i=22"),
                                     Ref(type: "HasEncoding", isForward: true, target: "ns=1;i=31"),
                                     Ref(type: "HasEncoding", isForward: true, target: "ns=1;i=32")],
                        structureFields: [.init(name: "Value", dataType: "Double", valueRank: -1, isOptional: false),
                                          .init(name: "Limits", dataType: "Double", valueRank: 1, isOptional: true)])
        let xml = Node(nodeId: "ns=1;i=31", browseName: "Default XML", displayName: "Default XML", nodeClass: .object)
        let binary = Node(nodeId: "ns=1;i=32", browseName: "Default Binary", displayName: "Default Binary", nodeClass: .object)
        let plan = SimModelPlanner.plan(snapshot([type, xml, binary]))
        let planned = plan.nodes.first { $0.browseName == "Setpoint" }
        XCTAssertEqual(planned?.structureFields.map(\.name), ["Value", "Limits"])
        XCTAssertEqual(planned?.structureFields.first?.dataType, OPCUANodeId(numericId: 11))
        XCTAssertEqual(planned?.structureFields.last?.isOptional, true)
        XCTAssertEqual(planned?.binaryEncodingId, OPCUANodeId(namespaceIndex: 1, numericId: 32))
    }

    func test_binaryEncoding_fromInverseReference() {
        let type = Node(nodeId: "ns=1;i=40", browseName: "1:Point", displayName: "Point", nodeClass: .dataType,
                        references: [Ref(type: "HasSubtype", isForward: false, target: "i=22")],
                        structureFields: [.init(name: "X", dataType: "Double", valueRank: -1, isOptional: false)])
        let binary = Node(nodeId: "ns=1;i=41", browseName: "Default Binary", displayName: "Default Binary", nodeClass: .object,
                          references: [Ref(type: "HasEncoding", isForward: false, target: "ns=1;i=40")])
        let plan = SimModelPlanner.plan(snapshot([type, binary]))
        XCTAssertEqual(plan.nodes.first { $0.browseName == "Point" }?.binaryEncodingId,
                       OPCUANodeId(namespaceIndex: 1, numericId: 41))
    }
}
