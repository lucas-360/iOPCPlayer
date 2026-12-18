//
//  NodeSetProjectMergeTests.swift
//  OPC_playerTests
//
//  Merging a NodeSet into a Professional-Editor project remaps namespace
//  indices and reseeds the NodeId counter, so new nodes never collide.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class NodeSetProjectMergeTests: XCTestCase {

    private let baseXML = """
    <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd">
      <NamespaceUris><Uri>urn:A</Uri></NamespaceUris>
      <UAObject NodeId="ns=1;i=1001" BrowseName="1:Plant"><DisplayName>Plant</DisplayName></UAObject>
      <UAObject NodeId="ns=1;i=1002" BrowseName="1:Line"><DisplayName>Line</DisplayName></UAObject>
    </UANodeSet>
    """

    /// File namespaces: ns=1 → urn:B (new), ns=2 → urn:A (already index 1 in the project).
    private let mergedXML = """
    <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd" xmlns:uax="http://opcfoundation.org/UA/2008/02/Types.xsd">
      <NamespaceUris><Uri>urn:B</Uri><Uri>urn:A</Uri></NamespaceUris>
      <Aliases><Alias Alias="NodeId">i=17</Alias></Aliases>
      <UAObject NodeId="ns=2;i=2500" BrowseName="2:Cell"><DisplayName>Cell</DisplayName></UAObject>
      <UAVariable NodeId="ns=1;i=1001" BrowseName="1:Target" ParentNodeId="ns=2;i=2500" DataType="NodeId">
        <DisplayName>Target</DisplayName>
        <References><Reference ReferenceType="HasComponent" IsForward="false">ns=2;i=2500</Reference></References>
        <Value><uax:NodeId><uax:Identifier>ns=2;i=1002</uax:Identifier></uax:NodeId></Value>
      </UAVariable>
    </UANodeSet>
    """

    private func parse(_ xml: String) async throws -> NodeSetParser.ParsedNodeSet {
        try await NodeSetParser().parse(xmlString: xml)
    }

    func test_merge_remapsNamespaces() async throws {
        let project = NodeSetProject(from: try await parse(baseXML))
        XCTAssertEqual(project.namespaceUris, ["http://opcfoundation.org/UA/", "urn:A"],
                       "Namespace table is indexed by namespace index")

        project.merge(from: try await parse(mergedXML))

        XCTAssertEqual(project.namespaceUris, ["http://opcfoundation.org/UA/", "urn:A", "urn:B"])
        let cell = try XCTUnwrap(project.objects.first { $0.displayName == "Cell" })
        XCTAssertEqual(cell.nodeId, "ns=1;i=2500", "urn:A nodes land in the project's ns=1")
        XCTAssertEqual(cell.browseName, "1:Cell")

        let target = try XCTUnwrap(project.variables.first { $0.displayName == "Target" })
        XCTAssertEqual(target.nodeId, "ns=2;i=1001", "urn:B nodes move to the appended ns=2")
        XCTAssertEqual(target.parentNodeId, "ns=1;i=2500")
        XCTAssertEqual(target.references.first?.targetNodeId, "ns=1;i=2500")
        XCTAssertEqual(target.value, "ns=1;i=1002", "NodeId values are remapped as well")
        XCTAssertEqual(project.allNodeIds.count, Set(project.allNodeIds).count, "No duplicate NodeIds")
    }

    func test_merge_reseedsCounter_soNewNodesDoNotCollide() async throws {
        let vm = ProfessionalNodeSetEditorViewModel()
        vm.adopt(NodeSetProject(from: try await parse(baseXML)))
        vm.currentProject?.merge(from: try await parse(mergedXML))

        vm.createObject()
        guard case .object(let created)? = vm.selectedItem else {
            return XCTFail("createObject should select the new object")
        }
        XCTAssertEqual(created.nodeId, "ns=1;i=2501", "Counter must continue after max(ns=1;i)")
        let ids = vm.currentProject?.allNodeIds ?? []
        XCTAssertEqual(ids.count, Set(ids).count)
    }

    func test_generateNodeId_skipsOccupiedIds() {
        let project = NodeSetProject(name: "P", namespaceUri: "urn:p", version: "1.0.0")
        let first = project.generateNodeId()                 // ns=1;i=1001
        // A node added behind the counter's back (e.g. manual NodeId edit).
        project.variables.append(EditableNode(nodeId: "ns=1;i=1002", browseName: "1:V",
                                              displayName: "V", nodeClass: .variable))
        let second = project.generateNodeId()

        XCTAssertEqual(first, "ns=1;i=1001")
        XCTAssertEqual(second, "ns=1;i=1003")
    }

    /// Model namespace ns=2 (DI-style file that lists a required model first).
    private let secondNamespaceModelXML = """
    <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd">
      <NamespaceUris><Uri>urn:base</Uri><Uri>urn:model</Uri></NamespaceUris>
      <Models><Model ModelUri="urn:model" Version="1.0.0" /></Models>
      <UAObject NodeId="ns=2;i=7000" BrowseName="2:Plant"><DisplayName>Plant</DisplayName></UAObject>
    </UANodeSet>
    """

    func test_newNodes_useTheModelNamespace_whenItIsNotOne() async throws {
        let parsed = try await parse(secondNamespaceModelXML)
        let vm = ProfessionalNodeSetEditorViewModel()
        vm.adopt(NodeSetProject(from: parsed))

        vm.createObject()
        guard case .object(let created)? = vm.selectedItem else {
            return XCTFail("createObject should select the new object")
        }
        XCTAssertEqual(created.nodeId, "ns=2;i=7001")
        XCTAssertEqual(created.browseName, "2:NewObject")
        vm.createEventType()
        guard case .eventType(let event)? = vm.selectedItem else { return XCTFail("No event type") }
        let exported = vm.currentProject?.toEditableNodeSet().nodes.first { $0.nodeId == event.nodeId }
        XCTAssertEqual(exported?.browseName, "2:NewEventType")

        // Classic editor: BrowseName in the same namespace as the generated NodeId.
        let editor = NodeSetEditorViewModel()
        editor.nodeSets = [EditableNodeSet.imported(from: parsed)]
        editor.selectedNodeSet = editor.nodeSets.first
        editor.createNode(ofClass: .object)
        XCTAssertEqual(editor.selectedNode?.nodeId, "ns=2;i=7001")
        XCTAssertEqual(editor.selectedNode?.browseName, "2:NewObject")
    }
}
