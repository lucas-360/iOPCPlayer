//
//  NodeSetViewModelTests.swift
//  OPC_playerTests
//
//  NodeSet browser: namespace indices match the ns= values, breadcrumbs work
//  with aliases, re-importing a file replaces its entry, closing frees it.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class NodeSetViewModelTests: XCTestCase {

    private static let xml = """
    <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd">
      <NamespaceUris><Uri>urn:browser</Uri></NamespaceUris>
      <Models><Model ModelUri="urn:browser" Version="1.0" /></Models>
      <Aliases>
        <Alias Alias="HasComponent">i=47</Alias>
        <Alias Alias="HasProperty">i=46</Alias>
        <Alias Alias="Organizes">i=35</Alias>
      </Aliases>
      <UAObject NodeId="ns=1;i=1" BrowseName="1:Plant">
        <DisplayName>Plant</DisplayName>
        <References><Reference ReferenceType="Organizes" IsForward="false">i=85</Reference></References>
      </UAObject>
      <UAVariable NodeId="ns=1;i=2" BrowseName="1:Speed" DataType="i=11">
        <DisplayName>Speed</DisplayName>
        <References><Reference ReferenceType="HasComponent" IsForward="false">ns=1;i=1</Reference></References>
      </UAVariable>
      <UAVariable NodeId="ns=1;i=3" BrowseName="EURange" DataType="i=884">
        <DisplayName>EURange</DisplayName>
        <References><Reference ReferenceType="i=46" IsForward="false">ns=1;i=2</Reference></References>
      </UAVariable>
    </UANodeSet>
    """

    private func writeFile(_ xml: String, name: String = "Browser.NodeSet2.xml") throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nsbrowser-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try xml.write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return url
    }

    func test_namespaceIndices_matchNsValues() async throws {
        let vm = NodeSetViewModel()
        await vm.importNodeSet(from: try writeFile(Self.xml))

        XCTAssertEqual(vm.namespaceTable, ["http://opcfoundation.org/UA/", "urn:browser"])
        XCTAssertEqual(vm.nodesInNamespace(1), 3)
        XCTAssertEqual(vm.nodesInNamespace(0), 0)
        XCTAssertTrue(vm.filterByModelUri("urn:browser"))
        XCTAssertEqual(vm.filterNamespaceIndex, 1)
        XCTAssertEqual(vm.filteredNodes.count, 3)
        XCTAssertTrue(vm.filterByModelUri("http://opcfoundation.org/UA/"))
        XCTAssertEqual(vm.filterNamespaceIndex, 0)
        XCTAssertFalse(vm.filterByModelUri("urn:unknown"))
    }

    func test_breadcrumb_resolvesAliasedAndNumericReferenceTypes() async throws {
        let vm = NodeSetViewModel()
        await vm.importNodeSet(from: try writeFile(Self.xml))
        let range = try XCTUnwrap(vm.findNode(byId: "ns=1;i=3"))

        vm.selectNode(range)

        XCTAssertEqual(vm.navigationPath.map(\.nodeId), ["ns=1;i=1", "ns=1;i=2", "ns=1;i=3"])
    }

    func test_reimport_replacesEntry_andCloseResetsState() async throws {
        let vm = NodeSetViewModel()
        let url = try writeFile(Self.xml)
        await vm.importNodeSet(from: url)
        let firstId = try XCTUnwrap(vm.selectedNodeSet?.id)
        vm.selectNode(try XCTUnwrap(vm.findNode(byId: "ns=1;i=2")))

        // Same file again (e.g. changed on disk): one entry, new content.
        await vm.importNodeSet(from: url)
        XCTAssertEqual(vm.parsedNodeSets.count, 1)
        XCTAssertNotEqual(vm.selectedNodeSet?.id, firstId)
        XCTAssertNil(vm.selectedNode, "Selection of the old version is dropped")

        // Same file name in another folder: a second entry.
        await vm.importNodeSet(from: try writeFile(Self.xml))
        XCTAssertEqual(vm.parsedNodeSets.count, 2)

        let selected = try XCTUnwrap(vm.selectedNodeSet?.id)
        vm.closeNodeSet(id: selected)
        XCTAssertEqual(vm.parsedNodeSets.count, 1)
        XCTAssertNotEqual(vm.selectedNodeSet?.id, selected)
        XCTAssertTrue(vm.navigationHistory.isEmpty)
    }

    /// The hierarchy tab and the labels work with alias names, standard
    /// names and NodeIds alike.
    func test_referenceTypes_andTypeLabels_resolveAliases() async throws {
        let vm = NodeSetViewModel()
        await vm.importNodeSet(from: try writeFile(Self.xml))
        XCTAssertTrue(vm.isReference("HasComponent", 47))
        XCTAssertTrue(vm.isReference("i=46", 46))
        XCTAssertTrue(vm.isReference("HasSubtype", 45), "Standard names without alias")
        XCTAssertFalse(vm.isReference("Organizes", 47))
        XCTAssertEqual(vm.typeLabel("i=11"), "Double")
        XCTAssertEqual(vm.typeLabel("i=47"), "HasComponent", "Alias name of the NodeId")
        XCTAssertEqual(vm.typeLabel("ns=1;i=2"), "Speed", "Node of the file")
    }
}
