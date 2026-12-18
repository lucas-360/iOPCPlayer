//
//  EditableNodeSetTests.swift
//  OPC_playerTests
//
//  Tests for EditableNodeSet and related editable model types
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
class EditableNodeSetTests: XCTestCase {

    // EditableNodeSet Init

    func test_defaultInit() {
        let nodeSet = EditableNodeSet()
        XCTAssertEqual(nodeSet.name, "NewNodeSet")
        XCTAssertEqual(nodeSet.version, "1.0.0")
        XCTAssertTrue(nodeSet.namespaceUri.contains("example.org"))
        XCTAssertFalse(nodeSet.namespaceUris.isEmpty)
        XCTAssertTrue(nodeSet.nodes.isEmpty)
    }

    func test_customInit() {
        let nodeSet = EditableNodeSet(
            name: "MyModel",
            namespaceUri: "http://example.com/UA/",
            version: "2.0.0"
        )
        XCTAssertEqual(nodeSet.name, "MyModel")
        XCTAssertEqual(nodeSet.namespaceUri, "http://example.com/UA/")
        XCTAssertEqual(nodeSet.version, "2.0.0")
    }

    func test_defaultNamespaces() {
        let nodeSet = EditableNodeSet()
        XCTAssertGreaterThanOrEqual(nodeSet.namespaceUris.count, 2)
        XCTAssertEqual(nodeSet.namespaceUris[0].uri, "http://opcfoundation.org/UA/")
    }

    func test_defaultAliases() {
        let nodeSet = EditableNodeSet()
        XCTAssertFalse(nodeSet.aliases.isEmpty, "Should have default aliases")
    }

    func test_defaultRequiredModels() {
        let nodeSet = EditableNodeSet()
        XCTAssertFalse(nodeSet.requiredModels.isEmpty, "Should require base UA model")
        XCTAssertEqual(nodeSet.requiredModels.first?.modelUri, "http://opcfoundation.org/UA/")
    }

    func test_identifiable() {
        let ns1 = EditableNodeSet(name: "A")
        let ns2 = EditableNodeSet(name: "B")
        XCTAssertNotEqual(ns1.id, ns2.id)
    }

    func test_timestamps() {
        let nodeSet = EditableNodeSet()
        XCTAssertNotNil(nodeSet.createdAt)
        XCTAssertNotNil(nodeSet.modifiedAt)
        XCTAssertNotNil(nodeSet.publicationDate)
    }

    // EditableNamespace

    func test_namespace_init() {
        let ns = EditableNamespace(index: 2, uri: "http://test.com/UA/")
        XCTAssertEqual(ns.index, 2)
        XCTAssertEqual(ns.uri, "http://test.com/UA/")
    }

    // EditableAlias

    func test_alias_init() {
        let alias = EditableAlias(name: "Boolean", nodeId: "i=1")
        XCTAssertEqual(alias.name, "Boolean")
        XCTAssertEqual(alias.nodeId, "i=1")
    }

    // EditableRequiredModel

    func test_requiredModel_init() {
        let model = EditableRequiredModel(
            modelUri: "http://opcfoundation.org/UA/",
            version: "1.05.03",
            publicationDate: "2023-12-15T00:00:00Z"
        )
        XCTAssertEqual(model.modelUri, "http://opcfoundation.org/UA/")
        XCTAssertEqual(model.version, "1.05.03")
    }

    // NodeId reseed after NodeSet duplication

    /// `NodeSetEditorViewModel.duplicateNodeSet` reseeds the copy's
    /// NodeId counter past the highest copied id, so the next generated NodeId can
    /// never collide with a node carried over from the original.
    func test_duplicateNodeSet_reseedsNodeIdCounter_noCollisionWithCopiedNodes() {
        let vm = NodeSetEditorViewModel()
        vm.createNewNodeSet()

        // Three nodes → ns=1;i=1001, ns=1;i=1002, ns=1;i=1003
        vm.createNode(ofClass: .object)
        vm.createNode(ofClass: .object)
        vm.createNode(ofClass: .object)

        guard let original = vm.selectedNodeSet else {
            return XCTFail("createNewNodeSet should select a node set")
        }
        let originalIds = Set(original.nodes.map(\.nodeId))
        XCTAssertEqual(originalIds.count, 3, "Precondition: three distinct node ids")

        // Duplicate — the copy carries the same three node ids.
        vm.duplicateNodeSet(original)
        guard let copy = vm.selectedNodeSet, copy.id != original.id else {
            return XCTFail("duplicateNodeSet should select the new copy")
        }
        let copiedIds = Set(copy.nodes.map(\.nodeId))
        XCTAssertEqual(copiedIds, originalIds, "Copy should carry the original node ids")

        // The next generated id in the copy must not collide with a copied node.
        vm.createNode(ofClass: .variable)
        guard let added = vm.selectedNode else {
            return XCTFail("createNode should select the newly created node")
        }
        XCTAssertFalse(added.nodeId.isEmpty, "Generated NodeId must be non-empty")
        XCTAssertFalse(copiedIds.contains(added.nodeId),
                       "Reseed must keep the new NodeId \(added.nodeId) out of the copied ids")
        XCTAssertEqual(copy.nodes.count, 4, "Copy should now hold four nodes")
    }

    // NodeId generation vs. manually assigned ids

    /// A manually added node that takes the counter's next id must not be
    /// handed out again by generateNodeId().
    func test_generateNodeId_skipsManuallyAddedId() {
        let nodeSet = EditableNodeSet()
        nodeSet.addNode(EditableNode(nodeId: "ns=1;i=1001", browseName: "1:Manual",
                                     displayName: "Manual", nodeClass: .object))
        let generated = nodeSet.generateNodeId()
        XCTAssertNotEqual(generated, "ns=1;i=1001")
        XCTAssertEqual(generated, "ns=1;i=1002")
    }

    /// addNode pulls the counter past a manually chosen, higher id.
    func test_addNode_pullsCounterPastManualId() {
        let nodeSet = EditableNodeSet()
        nodeSet.addNode(EditableNode(nodeId: "ns=1;i=5000", browseName: "1:High",
                                     displayName: "High", nodeClass: .object))
        XCTAssertEqual(nodeSet.generateNodeId(), "ns=1;i=5001")
    }

    /// Editing a node's id in place (bypassing addNode) must not cause a
    /// duplicate on the next generation.
    func test_generateNodeId_avoidsIdAssignedByEditing() {
        let nodeSet = EditableNodeSet()
        let first = EditableNode(nodeId: nodeSet.generateNodeId(), browseName: "1:A",
                                 displayName: "A", nodeClass: .object)   // ns=1;i=1001
        nodeSet.addNode(first)
        let second = EditableNode(nodeId: "ns=1;s=Temp", browseName: "1:B",
                                  displayName: "B", nodeClass: .object)
        nodeSet.addNode(second)
        second.nodeId = "ns=1;i=1002"   // user edits the NodeId field

        var ids = Set(nodeSet.nodes.map(\.nodeId))
        for _ in 0..<3 {
            let generated = nodeSet.generateNodeId()
            XCTAssertFalse(ids.contains(generated), "Collision on \(generated)")
            ids.insert(generated)
        }
    }

    /// Other namespaces and string ids never block ns=1 numeric generation.
    func test_generateNodeId_ignoresOtherNamespacesAndStringIds() {
        let nodeSet = EditableNodeSet()
        nodeSet.addNode(EditableNode(nodeId: "ns=2;i=9000", browseName: "2:X",
                                     displayName: "X", nodeClass: .object))
        nodeSet.addNode(EditableNode(nodeId: "ns=1;s=1001", browseName: "1:Y",
                                     displayName: "Y", nodeClass: .object))
        XCTAssertEqual(nodeSet.generateNodeId(), "ns=1;i=1001")
    }

    func test_duplicateNode_getsUniqueId() {
        let nodeSet = EditableNodeSet()
        let original = EditableNode(nodeId: "ns=1;i=1001", browseName: "1:Orig",
                                    displayName: "Orig", nodeClass: .variable)
        nodeSet.addNode(original)
        let copy = nodeSet.duplicateNode(original)
        XCTAssertNotEqual(copy.nodeId, original.nodeId)
        XCTAssertEqual(Set(nodeSet.nodes.map(\.nodeId)).count, nodeSet.nodes.count)
    }
}
