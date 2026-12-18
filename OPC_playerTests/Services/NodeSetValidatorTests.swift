//
//  NodeSetValidatorTests.swift
//  OPC_playerTests
//
//  Validation and export details the editors rely on: unfinished
//  references, duplicate sibling BrowseNames, UserAccessLevel, ParentNodeId
//  only on instances, unions without fields.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class NodeSetValidatorTests: XCTestCase {

    private func makeSet() -> EditableNodeSet {
        EditableNodeSet(name: "V", namespaceUri: "urn:v", version: "1.0")
    }

    func test_emptyReferenceTarget_isAnError_andNotExported() {
        let set = makeSet()
        let object = EditableNode(nodeId: "ns=1;i=1", browseName: "1:Plant", displayName: "Plant", nodeClass: .object)
        object.setTypeDefinition("i=58")
        object.references.append(EditableReference(referenceType: "HasComponent", isForward: true, targetNodeId: ""))
        set.addNode(object)

        let issues = NodeSetValidator.validate(set.snapshot())
        XCTAssertTrue(issues.contains { $0.severity == .error && $0.field == "References" && $0.nodeId == "ns=1;i=1" })
        XCTAssertFalse(set.exportToXML().contains("<Reference ReferenceType=\"HasComponent\"></Reference>"))
    }

    func test_duplicateSiblingBrowseNames_viaReferences_areErrors() {
        let set = makeSet()
        let parent = EditableNode(nodeId: "ns=1;i=1", browseName: "1:Pump", displayName: "Pump", nodeClass: .object)
        parent.setTypeDefinition("i=58")
        set.addNode(parent)
        for id in [2, 3] {
            let child = EditableNode(nodeId: "ns=1;i=\(id)", browseName: "1:Speed", displayName: "Speed", nodeClass: .variable)
            child.dataType = "Double"
            child.setTypeDefinition("i=63")
            child.references.append(EditableReference(referenceType: "HasComponent", isForward: false, targetNodeId: "ns=1;i=1"))
            set.addNode(child)
        }
        let issues = NodeSetValidator.validate(set.snapshot())
        XCTAssertTrue(issues.contains { $0.severity == .error && $0.nodeId == "ns=1;i=1" && $0.field == "BrowseName" })
    }

    func test_userAccessLevel_widerThanAccessLevel_isReported() {
        let set = makeSet()
        let variable = EditableNode(nodeId: "ns=1;i=1", browseName: "1:V", displayName: "V", nodeClass: .variable)
        variable.dataType = "Double"
        variable.setTypeDefinition("i=63")
        variable.accessLevel = 1
        variable.userAccessLevel = 3
        set.addNode(variable)
        XCTAssertTrue(NodeSetValidator.validate(set.snapshot()).contains { $0.field == "UserAccessLevel" && $0.severity == .warning })
    }

    func test_parentNodeId_isOnlyWrittenForInstances() {
        let set = makeSet()
        let type = EditableNode(nodeId: "ns=1;i=1", browseName: "1:PumpType", displayName: "PumpType", nodeClass: .objectType)
        type.parentNodeId = "i=58"
        type.setSupertype("i=58")
        set.addNode(type)
        let object = EditableNode(nodeId: "ns=1;i=2", browseName: "1:P1", displayName: "P1", nodeClass: .object)
        object.parentNodeId = "i=85"
        object.setTypeDefinition("ns=1;i=1")
        object.references.append(EditableReference(referenceType: "Organizes", isForward: false, targetNodeId: "i=85"))
        set.addNode(object)

        let xml = set.exportToXML()
        XCTAssertFalse(xml.contains("BrowseName=\"1:PumpType\" ParentNodeId"), "UAObjectType has no ParentNodeId")
        XCTAssertTrue(xml.contains("ParentNodeId=\"i=85\""))
    }

    func test_unionWithoutFields_keepsIsUnion() {
        let set = makeSet()
        let union = EditableNode(nodeId: "ns=1;i=1", browseName: "1:Choice", displayName: "Choice", nodeClass: .dataType)
        union.isUnion = true
        union.setSupertype("i=12756")
        set.addNode(union)
        XCTAssertTrue(set.exportToXML().contains("IsUnion=\"true\""))
    }

    func test_typesWithTheSameBrowseName_areWarnedAbout() {
        let set = makeSet()
        for id in [1, 2] {
            let type = EditableNode(nodeId: "ns=1;i=\(id)", browseName: "1:NewObjectType", displayName: "T", nodeClass: .objectType)
            type.setSupertype("i=58")
            set.addNode(type)
        }
        XCTAssertTrue(NodeSetValidator.validate(set.snapshot()).contains { $0.field == "BrowseName" && $0.severity == .warning })
    }
}
