//
//  EditableNodeSetOperationsTests.swift
//  OPC_playerTests
//
//  Structural edits of EditableNodeSet: namespace removal with remapping,
//  cascading node removal with reference cleanup, deep duplication, the
//  model URI / namespace table coupling and undo / redo.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

/// Element of the generic undo-delta test.
private nonisolated struct DeltaItem: Identifiable, Equatable {
    let id: Int
    var value: String
}

@MainActor
final class EditableNodeSetOperationsTests: XCTestCase {

    private func node(_ nodeId: String, _ browseName: String, _ nodeClass: EditableNodeClass = .object,
                      parent: String? = nil, reference: String = "HasComponent") -> EditableNode {
        let node = EditableNode(nodeId: nodeId, browseName: browseName, displayName: browseName, nodeClass: nodeClass)
        if let parent {
            node.parentNodeId = parent
            node.references.append(EditableReference(referenceType: reference, isForward: false, targetNodeId: parent))
        }
        return node
    }

    // Namespaces

    func test_removeNamespace_protectsUAAndModelNamespace() {
        let set = EditableNodeSet(name: "NS", namespaceUri: "urn:model")
        XCTAssertEqual(set.removeNamespace(at: 0), .protected)
        XCTAssertEqual(set.removeNamespace(at: 1), .protected)
        XCTAssertEqual(set.namespaceUris.count, 2)
    }

    func test_removeNamespace_refusesWhileUsed() {
        let set = EditableNodeSet(name: "NS", namespaceUri: "urn:model")
        set.addNamespace("urn:di")
        let device = node("ns=1;i=1", "1:Device")
        device.references.append(EditableReference(referenceType: "HasTypeDefinition", isForward: true,
                                                   targetNodeId: "ns=2;i=1002"))
        set.nodes = [device]

        guard case .inUse(let count) = set.removeNamespace(at: 2) else {
            return XCTFail("A used namespace must not be removed")
        }
        XCTAssertEqual(count, 1)
        XCTAssertEqual(set.namespaceUris.map(\.uri), ["http://opcfoundation.org/UA/", "urn:model", "urn:di"])
    }

    func test_removeNamespace_remapsHigherIndices() {
        let set = EditableNodeSet(name: "NS", namespaceUri: "urn:model")
        set.addNamespace("urn:unused")
        set.addNamespace("urn:machinery")
        set.requiredModels.append(EditableRequiredModel(modelUri: "urn:unused"))
        set.aliases.append(EditableAlias(name: "MachineType", nodeId: "ns=3;i=1001"))
        let machine = node("ns=3;i=5", "3:Machine", parent: "ns=1;i=1")
        machine.dataType = "ns=3;i=7"
        let line = node("ns=1;i=1", "1:Line")
        line.references.append(EditableReference(referenceType: "HasComponent", isForward: true, targetNodeId: "ns=3;i=5"))
        set.nodes = [line, machine]

        XCTAssertEqual(set.removeNamespace(at: 2), .removed)

        XCTAssertEqual(set.namespaceUris.map(\.uri), ["http://opcfoundation.org/UA/", "urn:model", "urn:machinery"])
        XCTAssertEqual(set.namespaceUris.map(\.index), [0, 1, 2])
        XCTAssertEqual(machine.nodeId, "ns=2;i=5")
        XCTAssertEqual(machine.browseName, "2:Machine")
        XCTAssertEqual(machine.dataType, "ns=2;i=7")
        XCTAssertEqual(line.references.first?.targetNodeId, "ns=2;i=5")
        XCTAssertEqual(set.aliases.first { $0.name == "MachineType" }?.nodeId, "ns=2;i=1001")
        XCTAssertFalse(set.requiredModels.contains { $0.modelUri == "urn:unused" })
    }

    func test_modelUri_isTheNamespaceTableEntry() {
        let set = EditableNodeSet(name: "NS", namespaceUri: "urn:old")
        set.namespaceUri = "urn:new"
        XCTAssertEqual(set.namespaceUris[1].uri, "urn:new")
        set.namespaceUris[1].uri = "urn:edited"
        XCTAssertEqual(set.namespaceUri, "urn:edited")
    }

    // Removal

    func test_removeNode_cascadesOwnedChildren_andCleansReferences() {
        let set = EditableNodeSet(name: "Remove", namespaceUri: "urn:r")
        let folder = node("ns=1;i=1", "1:Folder")
        let line = node("ns=1;i=2", "1:Line", parent: "ns=1;i=1", reference: "Organizes")
        folder.references.append(EditableReference(referenceType: "Organizes", isForward: true, targetNodeId: "ns=1;i=2"))
        let speed = node("ns=1;i=3", "1:Speed", .variable, parent: "ns=1;i=2")
        let unit = node("ns=1;i=4", "EngineeringUnits", .variable, parent: "ns=1;i=3", reference: "HasProperty")
        let other = node("ns=1;i=5", "1:Other")
        other.references.append(EditableReference(referenceType: "i=41", isForward: true, targetNodeId: "ns=1;i=3"))
        set.nodes = [folder, line, speed, unit, other]

        let removed = set.removeNodes([line])

        XCTAssertEqual(Set(removed.map(\.nodeId)), ["ns=1;i=2", "ns=1;i=3", "ns=1;i=4"])
        XCTAssertEqual(set.nodes.map(\.nodeId), ["ns=1;i=1", "ns=1;i=5"])
        XCTAssertTrue(folder.references.isEmpty, "The parent no longer points at the removed node")
        XCTAssertTrue(other.references.isEmpty, "Dangling references are removed")
        XCTAssertTrue(NodeSetValidator.validate(set.snapshot()).filter { $0.field == "References" && $0.severity == .error }.isEmpty)
    }

    func test_removeNode_keepsChildWithAnotherParent_andTerminatesOnCycles() {
        let set = EditableNodeSet(name: "Remove", namespaceUri: "urn:r")
        let a = node("ns=1;i=1", "1:A")
        let b = node("ns=1;i=2", "1:B")
        let shared = node("ns=1;i=3", "1:Shared", parent: "ns=1;i=1")
        shared.references.append(EditableReference(referenceType: "Organizes", isForward: false, targetNodeId: "ns=1;i=2"))
        // Cycle: A owns C, C owns A.
        let c = node("ns=1;i=4", "1:C", parent: "ns=1;i=1")
        a.references.append(EditableReference(referenceType: "HasComponent", isForward: false, targetNodeId: "ns=1;i=4"))
        set.nodes = [a, b, shared, c]

        set.removeNode(a)

        XCTAssertTrue(set.nodes.contains { $0 === shared }, "Still organized by B")
        XCTAssertTrue(set.nodes.contains { $0 === b })
        XCTAssertFalse(set.nodes.contains { $0 === c })
        XCTAssertEqual(shared.parentNodeId, "", "ParentNodeId of a removed parent is cleared")
    }

    // Duplication

    func test_duplicate_copiesOwnedSubtree_withoutSharingChildren() {
        let set = EditableNodeSet(name: "Dup", namespaceUri: "urn:d")
        let machine = node("ns=1;i=1001", "1:Machine")
        let speed = node("ns=1;i=1002", "1:Speed", .variable, parent: "ns=1;i=1001")
        let start = node("ns=1;i=1003", "1:Start", .method, parent: "ns=1;i=1001")
        start.inputArguments = [EditableArgument(name: "rpm", dataType: "Double")]
        let arguments = node("ns=1;i=1004", "InputArguments", .variable, parent: "ns=1;i=1003", reference: "HasProperty")
        start.references.append(EditableReference(referenceType: "HasProperty", isForward: true, targetNodeId: "ns=1;i=1004"))
        set.nodes = [machine, speed, start, arguments]

        let copy = set.duplicateNode(machine)

        XCTAssertEqual(set.nodes.count, 7, "Machine, Speed and Start are copied; the argument property is not")
        let copies = set.nodes.suffix(3)
        XCTAssertEqual(Set(copies.map(\.nodeId)).intersection(["ns=1;i=1001", "ns=1;i=1002", "ns=1;i=1003"]), [])
        let speedCopy = copies.first { $0.displayName == "1:Speed" }
        XCTAssertEqual(speedCopy?.parentNodeId, copy.nodeId)
        XCTAssertEqual(speedCopy?.browseName, "1:Speed", "Children keep their BrowseNames")
        XCTAssertEqual(copy.browseName, "1:Machine_Copy")
        let startCopy = copies.first { $0.displayName == "1:Start" }
        XCTAssertFalse(startCopy?.references.contains { $0.targetNodeId == "ns=1;i=1004" } ?? true,
                       "The copy does not point at the original's argument property")

        // Export: exactly one InputArguments per method.
        let xml = set.exportToXML()
        XCTAssertEqual(xml.components(separatedBy: "BrowseName=\"InputArguments\"").count - 1, 2)
    }

    // Undo / redo

    func test_undoRedo_restoresNodesWithTheirIdentity() {
        let set = EditableNodeSet(name: "Undo", namespaceUri: "urn:u")
        let parent = node("ns=1;i=1", "1:Parent")
        let child = node("ns=1;i=2", "1:Child", .variable, parent: "ns=1;i=1")
        set.nodes = [parent, child]
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false

        undoManager.beginUndoGrouping()
        set.performUndoable("Delete", undoManager: undoManager) {
            set.removeNodes([parent])
        }
        undoManager.endUndoGrouping()
        XCTAssertTrue(set.nodes.isEmpty)

        undoManager.undo()
        XCTAssertEqual(set.nodes.count, 2)
        XCTAssertTrue(set.nodes[0] === parent, "Undo brings back the same instance")
        XCTAssertTrue(set.nodes[1] === child)
        XCTAssertEqual(child.references.first?.targetNodeId, "ns=1;i=1")

        undoManager.redo()
        XCTAssertTrue(set.nodes.isEmpty)
    }

    func test_compactedDelta_appliesLikeTheFullLists() {
        let base = (0..<8).map { DeltaItem(id: $0, value: "v\($0)") }
        var changed = base
        changed.remove(at: 3)                              // removed
        changed.insert(DeltaItem(id: 20, value: "new"), at: 5)  // inserted
        changed.insert(DeltaItem(id: 21, value: "new2"), at: 6) // inserted after an insert
        changed[0].value = "edited"                        // changed
        changed.append(DeltaItem(id: 22, value: "tail"))

        for (from, to) in [(base, changed), (changed, base)] {
            let reduced = NodeSetUndoDelta.compacted(from: from, to: to)
            XCTAssertLessThan(reduced.from.count + reduced.to.count, from.count + to.count)
            for current in [from, to, from.filter { $0.id != 1 }] {
                XCTAssertEqual(NodeSetUndoDelta.apply(from: reduced.from, to: reduced.to, onto: current),
                               NodeSetUndoDelta.apply(from: from, to: to, onto: current))
            }
        }
        XCTAssertTrue(NodeSetUndoDelta.compacted(from: base, to: base).from.isEmpty)
    }

    func test_undoOfADeletion_inALargeSet_restoresThePosition() {
        let set = EditableNodeSet(name: "Undo", namespaceUri: "urn:u")
        set.nodes = (1...200).map { node("ns=1;i=\($0)", "1:N\($0)") }
        let order = set.nodes.map(\.id)
        let removed = set.nodes[100]
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false

        undoManager.beginUndoGrouping()
        set.performUndoable("Delete", undoManager: undoManager) { set.removeNodes([removed]) }
        undoManager.endUndoGrouping()
        set.nodes[0].displayName = "Later edit"

        undoManager.undo()
        XCTAssertEqual(set.nodes.map(\.id), order)
        XCTAssertTrue(set.nodes[100] === removed)
        XCTAssertEqual(set.nodes[0].displayName, "Later edit")
        undoManager.redo()
        XCTAssertEqual(set.nodes.count, 199)
    }

    func test_undo_restoresNamespaceTable() {
        let set = EditableNodeSet(name: "Undo", namespaceUri: "urn:u")
        set.addNamespace("urn:extra")
        set.addNamespace("urn:last")
        let last = node("ns=3;i=1", "3:Last")
        set.nodes = [last]
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false

        undoManager.beginUndoGrouping()
        set.performUndoable("Remove Namespace", undoManager: undoManager) {
            set.removeNamespace(at: 2)
        }
        undoManager.endUndoGrouping()
        XCTAssertEqual(last.nodeId, "ns=2;i=1")

        undoManager.undo()
        XCTAssertEqual(set.namespaceUris.map(\.uri), ["http://opcfoundation.org/UA/", "urn:u", "urn:extra", "urn:last"])
        XCTAssertEqual(last.nodeId, "ns=3;i=1")
    }

    func test_undo_revertsOnlyItsOwnStep_andKeepsLaterUnregisteredEdits() {
        let set = EditableNodeSet(name: "Undo", namespaceUri: "urn:u")
        let other = node("ns=1;i=1", "1:Other")
        other.references.append(EditableReference(referenceType: "Organizes", isForward: true, targetNodeId: "i=85"))
        set.nodes = [other]
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false

        undoManager.beginUndoGrouping()
        let added = node("ns=1;i=2", "1:Added")
        set.performUndoable("Add Node", undoManager: undoManager) { set.addNode(added) }
        undoManager.endUndoGrouping()

        // Edits that are no undo steps (property bindings, plain alias edits).
        other.displayName = "Renamed"
        other.references.removeAll()
        set.aliases.append(EditableAlias(name: "Mine", nodeId: "i=1"))

        undoManager.undo()
        XCTAssertEqual(set.nodes.map(\.nodeId), ["ns=1;i=1"])
        XCTAssertEqual(other.displayName, "Renamed", "A later edit of another node survives the undo")
        XCTAssertTrue(other.references.isEmpty)
        XCTAssertTrue(set.aliases.contains { $0.name == "Mine" })

        undoManager.redo()
        XCTAssertEqual(set.nodes.map(\.nodeId), ["ns=1;i=1", "ns=1;i=2"])
        XCTAssertTrue(set.nodes[1] === added)
        XCTAssertEqual(other.displayName, "Renamed")
    }

    func test_undoRemoveNamespace_keepsLaterEditsOfRemappedNodes() {
        let set = EditableNodeSet(name: "Undo", namespaceUri: "urn:u")
        set.addNamespace("urn:extra")
        set.addNamespace("urn:last")
        let last = node("ns=3;i=1", "3:Last")
        set.nodes = [last]
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false

        undoManager.beginUndoGrouping()
        set.performUndoable("Remove Namespace", undoManager: undoManager) { set.removeNamespace(at: 2) }
        undoManager.endUndoGrouping()
        last.displayName = "Edited"

        undoManager.undo()
        XCTAssertEqual(last.nodeId, "ns=3;i=1")
        XCTAssertEqual(last.browseName, "3:Last")
        XCTAssertEqual(last.displayName, "Edited")
    }

    func test_viewModelReferenceAndAliasEdits_areUndoSteps() {
        let vm = NodeSetEditorViewModel()
        vm.createNewNodeSet()
        vm.createNode(ofClass: .object)
        let target = vm.selectedNode
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        vm.undoManager = undoManager
        let referenceCount = target?.references.count ?? 0
        let aliasCount = vm.selectedNodeSet?.aliases.count ?? 0

        undoManager.beginUndoGrouping()
        if let target { vm.addReference(to: target) }
        undoManager.endUndoGrouping()
        undoManager.beginUndoGrouping()
        vm.addAlias()
        undoManager.endUndoGrouping()
        XCTAssertEqual(target?.references.count, referenceCount + 1)
        XCTAssertEqual(vm.selectedNodeSet?.aliases.count, aliasCount + 1)

        undoManager.undo()
        XCTAssertEqual(vm.selectedNodeSet?.aliases.count, aliasCount)
        undoManager.undo()
        XCTAssertEqual(target?.references.count, referenceCount)
        XCTAssertNil(vm.selectedReference, "The undone reference is no longer selected")
    }

    // Raw XML after namespace removal

    private static let rawValueXML = """
    <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd" xmlns:uax="http://opcfoundation.org/UA/2008/02/Types.xsd">
      <NamespaceUris><Uri>urn:model</Uri></NamespaceUris>
      <UAVariable NodeId="ns=1;i=1" BrowseName="1:NamespaceVersion" DataType="String">
        <DisplayName>NamespaceVersion</DisplayName>
        <Value><uax:String>1.04.0</uax:String></Value>
      </UAVariable>
      <UADataType NodeId="ns=1;i=2" BrowseName="1:Point">
        <DisplayName>Point</DisplayName>
        <References><Reference ReferenceType="HasSubtype" IsForward="false">i=22</Reference></References>
        <Definition Name="1:Point"><Field Name="X" DataType="i=11" /></Definition>
      </UADataType>
    </UANodeSet>
    """

    func test_removeNamespace_keepsEditedValueAndDefinition_overImportedXml() async throws {
        let set = EditableNodeSet.imported(from: try await NodeSetParser().parse(xmlString: Self.rawValueXML))
        let version = try XCTUnwrap(set.nodes.first { $0.nodeId == "ns=1;i=1" })
        let point = try XCTUnwrap(set.nodes.first { $0.nodeId == "ns=1;i=2" })
        XCTAssertNotNil(version.rawValueXml)
        version.value = "9.9.9"
        point.structureFields[0].name = "Abscissa"

        set.addNamespace("urn:unused")
        XCTAssertEqual(set.removeNamespace(at: 2), .removed)
        let xml = set.exportToXML()

        XCTAssertTrue(xml.contains("9.9.9"))
        XCTAssertFalse(xml.contains("1.04.0"), "The imported value must not come back")
        XCTAssertTrue(xml.contains("Name=\"Abscissa\""))
        XCTAssertFalse(xml.contains("Name=\"X\""))
    }

    func test_removeNamespace_keepsUntouchedImportedXml() async throws {
        let set = EditableNodeSet.imported(from: try await NodeSetParser().parse(xmlString: Self.rawValueXML))
        set.addNamespace("urn:unused")
        XCTAssertEqual(set.removeNamespace(at: 2), .removed)
        XCTAssertNotNil(set.nodes.first { $0.nodeId == "ns=1;i=1" }?.snapshot().passthroughValueXml)
        XCTAssertNotNil(set.nodes.first { $0.nodeId == "ns=1;i=2" }?.snapshot().passthroughDefinitionXml)
    }

    func test_viewModelDelete_isOneUndoStep() {
        let vm = NodeSetEditorViewModel()
        vm.createNewNodeSet()
        vm.createNode(ofClass: .object)
        vm.createNode(ofClass: .object)
        let nodes = vm.selectedNodeSet?.nodes ?? []
        XCTAssertEqual(nodes.count, 2)
        // Without run-loop grouping, every registration needs an explicit group.
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        vm.undoManager = undoManager

        undoManager.beginUndoGrouping()
        vm.deleteNodes(nodes)
        undoManager.endUndoGrouping()
        XCTAssertEqual(vm.selectedNodeSet?.nodes.count, 0)

        undoManager.undo()
        XCTAssertEqual(vm.selectedNodeSet?.nodes.count, 2)
        XCTAssertTrue(vm.hasUnsavedChanges)
    }
}
