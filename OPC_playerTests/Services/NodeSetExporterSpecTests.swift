//
//  NodeSetExporterSpecTests.swift
//  OPC_playerTests
//
//  Verifies that NodeSetExporter emits UA Part 6 spec-conformant XML for
//  the modeling primitives: method arguments as
//  separate property nodes, StructureDefinition / EnumDefinition blocks,
//  EnumStrings + EnumValues helper properties, HasEncoding default-binary
//  encoding object, and auto-emitted HasModellingRule references.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class NodeSetExporterSpecTests: XCTestCase {

    // Method argument property nodes

    func test_method_emits_input_and_output_arguments_as_property_nodes() {
        let nodeSet = EditableNodeSet(name: "MethodTest", namespaceUri: "http://test.local/")

        let method = EditableNode(nodeId: "ns=1;i=200",
                                  browseName: "1:DoWork",
                                  displayName: "DoWork",
                                  nodeClass: .method)
        method.inputArguments = [
            EditableArgument(name: "input1", dataType: "Int32", valueRank: -1, description: "input desc")
        ]
        method.outputArguments = [
            EditableArgument(name: "output1", dataType: "Double", valueRank: -1, description: "output desc")
        ]
        nodeSet.nodes.append(method)

        let xml = nodeSet.exportToXML()

        // No XML comment placeholder anymore.
        XCTAssertFalse(xml.contains("<!-- InputArguments -->"),
                       "Exporter still emits comment-style InputArguments stub")

        // Spec-conformant InputArguments / OutputArguments property nodes
        // (standard BrowseNames live in namespace 0, as open62541 expects).
        XCTAssertTrue(xml.contains("BrowseName=\"InputArguments\""),
                      "Missing InputArguments property node")
        XCTAssertTrue(xml.contains("BrowseName=\"OutputArguments\""),
                      "Missing OutputArguments property node")
        // Each property carries the Argument DataType (i=296), is ValueRank=1,
        // and back-references the Method via HasProperty + has Mandatory rule.
        XCTAssertTrue(xml.contains("DataType=\"i=296\""))
        XCTAssertTrue(xml.contains("ValueRank=\"1\""))
        XCTAssertTrue(xml.contains("<Reference ReferenceType=\"HasProperty\" IsForward=\"false\">ns=1;i=200</Reference>"))
        XCTAssertTrue(xml.contains("<Reference ReferenceType=\"HasModellingRule\">i=78</Reference>"))
        // Argument ExtensionObject TypeId is i=297 (Argument default binary).
        XCTAssertTrue(xml.contains("<uax:Identifier>i=297</uax:Identifier>"))
    }

    // Placement (shared with the C++ generator and the simulation planner)

    func test_placement_bareParentNodeIdGetsItsReference_existingOnesAreNotDoubled() {
        let nodeSet = EditableNodeSet(name: "Placement", namespaceUri: "http://test.local/")
        let machine = EditableNode(nodeId: "ns=1;i=1", browseName: "1:Machine", displayName: "Machine", nodeClass: .object)
        machine.references = [EditableReference(referenceType: "Organizes", isForward: false, targetNodeId: "i=85")]
        // ParentNodeId only (no reference): placed below it with HasComponent.
        let speed = EditableNode(nodeId: "ns=1;i=2", browseName: "1:Speed", displayName: "Speed", nodeClass: .variable)
        speed.parentNodeId = "ns=1;i=1"
        // Placed by the parent's forward reference: nothing is added.
        let state = EditableNode(nodeId: "ns=1;i=3", browseName: "1:State", displayName: "State", nodeClass: .variable)
        machine.references.append(EditableReference(referenceType: "HasProperty", isForward: true, targetNodeId: "ns=1;i=3"))
        // Nothing places it: below Objects instead of unreachable.
        let orphan = EditableNode(nodeId: "ns=1;i=4", browseName: "1:Orphan", displayName: "Orphan", nodeClass: .object)
        // An encoding is attached by HasEncoding only and stays outside.
        let encoding = EditableNode(nodeId: "ns=1;i=5", browseName: "1:Encoding", displayName: "Encoding", nodeClass: .object)
        encoding.references = [EditableReference(referenceType: "HasEncoding", isForward: false, targetNodeId: "ns=1;i=9")]
        nodeSet.nodes = [machine, speed, state, orphan, encoding]

        let xml = nodeSet.exportToXML()

        func element(_ nodeId: String) -> String {
            guard let start = xml.range(of: "NodeId=\"\(nodeId)\"") else { return "" }
            let rest = xml[start.lowerBound...]
            let end = rest.range(of: "</UA")?.lowerBound ?? rest.endIndex
            return String(rest[..<end])
        }
        XCTAssertTrue(element("ns=1;i=2").contains("<Reference ReferenceType=\"HasComponent\" IsForward=\"false\">ns=1;i=1</Reference>"))
        XCTAssertFalse(element("ns=1;i=3").contains("IsForward=\"false\""), "Already placed by the parent")
        XCTAssertEqual(element("ns=1;i=1").components(separatedBy: ">i=85<").count - 1, 1, "Not placed twice")
        XCTAssertTrue(element("ns=1;i=4").contains("<Reference ReferenceType=\"Organizes\" IsForward=\"false\">i=85</Reference>"))
        XCTAssertFalse(element("ns=1;i=5").contains("i=85"), "Encodings stay outside the hierarchy")
    }

    // StructureDefinition + HasEncoding

    func test_dataType_with_structureFields_emits_definition_and_default_binary() {
        let nodeSet = EditableNodeSet(name: "StructTest", namespaceUri: "http://test.local/")

        let dt = EditableNode(nodeId: "ns=1;i=3001",
                              browseName: "1:Point2D",
                              displayName: "Point2D",
                              nodeClass: .dataType)
        dt.structureFields = [
            StructureField(name: "X", dataType: "Double"),
            StructureField(name: "Y", dataType: "Double")
        ]
        nodeSet.nodes.append(dt)

        let xml = nodeSet.exportToXML()

        // <Definition Name="1:Point2D"> ... <Field Name="X" .../> ... </Definition>
        // (Definition Name carries the namespace-qualified BrowseName, as in
        // the official OPC Foundation companion NodeSets.)
        XCTAssertTrue(xml.contains("<Definition Name=\"1:Point2D\""),
                      "Missing <Definition> for StructuredDataType")
        XCTAssertTrue(xml.contains("Name=\"X\""))
        XCTAssertTrue(xml.contains("Name=\"Y\""))

        // Default Binary encoding object emitted as sibling UAObject with
        // HasEncoding back-ref and HasTypeDefinition i=76 (DataTypeEncodingType).
        XCTAssertTrue(xml.contains("BrowseName=\"Default Binary\""),
                      "Missing Default Binary encoding object (ns=0 BrowseName)")
        XCTAssertTrue(xml.contains("<Reference ReferenceType=\"HasEncoding\" IsForward=\"false\">ns=1;i=3001</Reference>"))
        XCTAssertTrue(xml.contains("<Reference ReferenceType=\"HasTypeDefinition\">i=76</Reference>"))
    }

    // EnumDefinition + EnumStrings + EnumValues

    func test_dataType_with_enumValues_emits_definition_strings_and_values() {
        let nodeSet = EditableNodeSet(name: "EnumTest", namespaceUri: "http://test.local/")

        let dt = EditableNode(nodeId: "ns=1;i=3002",
                              browseName: "1:MachineState",
                              displayName: "MachineState",
                              nodeClass: .dataType)
        dt.enumValues = [
            EnumValueEntry(name: "Idle",    value: 0, valueDescription: "no work"),
            EnumValueEntry(name: "Running", value: 1, valueDescription: "active"),
            EnumValueEntry(name: "Fault",   value: 2)
        ]
        nodeSet.nodes.append(dt)

        let xml = nodeSet.exportToXML()

        XCTAssertTrue(xml.contains("<Definition Name=\"1:MachineState\""))
        XCTAssertTrue(xml.contains("Name=\"Idle\" Value=\"0\""))
        XCTAssertTrue(xml.contains("Name=\"Running\" Value=\"1\""))
        XCTAssertTrue(xml.contains("Name=\"Fault\" Value=\"2\""))

        // Values 0, 1, 2: EnumStrings (index = value) and no second representation.
        XCTAssertTrue(xml.contains("BrowseName=\"EnumStrings\""))
        XCTAssertTrue(xml.contains("<uax:Text>Idle</uax:Text>"))
        XCTAssertTrue(xml.contains("<uax:Text>Running</uax:Text>"))
        XCTAssertFalse(xml.contains("BrowseName=\"EnumValues\""))
    }

    func test_nonContiguousEnum_emitsOnlyEnumValues() {
        let nodeSet = EditableNodeSet(name: "EnumGaps", namespaceUri: "http://test.local/")
        let dt = EditableNode(nodeId: "ns=1;i=3003", browseName: "1:Power",
                              displayName: "Power", nodeClass: .dataType)
        dt.enumValues = [EnumValueEntry(name: "Off", value: 0), EnumValueEntry(name: "On", value: 10),
                         EnumValueEntry(name: "Fault", value: 20)]
        nodeSet.nodes.append(dt)

        let xml = nodeSet.exportToXML()

        XCTAssertFalse(xml.contains("BrowseName=\"EnumStrings\""), "EnumStrings would map On to 1")
        XCTAssertTrue(xml.contains("BrowseName=\"EnumValues\""))
        XCTAssertTrue(xml.contains("DataType=\"i=7594\""))
        XCTAssertTrue(xml.contains("<uax:Value>20</uax:Value>"))
        // XML encoding of EnumValueType is i=7616 (i=8251 is the binary encoding).
        XCTAssertTrue(xml.contains("<uax:Identifier>i=7616</uax:Identifier>"))
        XCTAssertFalse(xml.contains("<uax:Identifier>i=8251</uax:Identifier>"))
    }

    func test_importedEnumStrings_withGaps_isReplacedByEnumValues() async throws {
        let xml = """
        <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd" xmlns:uax="http://opcfoundation.org/UA/2008/02/Types.xsd">
          <NamespaceUris><Uri>urn:e</Uri></NamespaceUris>
          <UADataType NodeId="ns=1;i=10" BrowseName="1:Legacy">
            <DisplayName>Legacy</DisplayName>
            <References><Reference ReferenceType="i=45" IsForward="false">i=29</Reference></References>
          </UADataType>
          <UAVariable NodeId="ns=1;i=11" BrowseName="EnumStrings" ParentNodeId="ns=1;i=10" DataType="i=21" ValueRank="1">
            <DisplayName>EnumStrings</DisplayName>
            <References><Reference ReferenceType="i=46" IsForward="false">ns=1;i=10</Reference></References>
            <Value><uax:ListOfLocalizedText><uax:LocalizedText><uax:Text>A</uax:Text></uax:LocalizedText></uax:ListOfLocalizedText></Value>
          </UAVariable>
        </UANodeSet>
        """
        let set = EditableNodeSet.imported(from: try await NodeSetParser().parse(xmlString: xml))
        set.nodes.first { $0.nodeId == "ns=1;i=10" }?.enumValues.append(EnumValueEntry(name: "Z", value: 9))

        let result = NodeSetExporter().export(set)

        XCTAssertFalse(result.xml.contains("BrowseName=\"EnumStrings\""))
        XCTAssertTrue(result.xml.contains("BrowseName=\"EnumValues\""))
        XCTAssertTrue(result.warnings.contains { $0.nodeId == "ns=1;i=10" })
    }

    // Auto-emitted HasModellingRule

    func test_node_with_modellingRule_auto_emits_HasModellingRule_reference() {
        let nodeSet = EditableNodeSet(name: "RuleTest", namespaceUri: "http://test.local/")

        let obj = EditableNode(nodeId: "ns=1;i=400",
                               browseName: "1:Component",
                               displayName: "Component",
                               nodeClass: .object)
        obj.modellingRule = .mandatoryPlaceholder
        nodeSet.nodes.append(obj)

        let xml = nodeSet.exportToXML()

        // i=11508 is the correct MandatoryPlaceholder NodeId per spec.
        XCTAssertTrue(xml.contains("<Reference ReferenceType=\"HasModellingRule\""),
                      "HasModellingRule reference missing")
        XCTAssertTrue(xml.contains("i=11508"),
                      "Wrong NodeId for MandatoryPlaceholder modelling rule")
    }

    // Method arguments are emitted exactly once

    func test_method_with_existing_argument_child_emits_arguments_once() {
        let nodeSet = EditableNodeSet(name: "DupArgs", namespaceUri: "http://test.local/")

        let method = EditableNode(nodeId: "ns=1;i=200", browseName: "1:DoWork",
                                  displayName: "DoWork", nodeClass: .method)
        method.inputArguments = [EditableArgument(name: "speed", dataType: "Double")]
        method.references = [EditableReference(referenceType: "HasProperty", isForward: true,
                                               targetNodeId: "ns=1;i=201")]

        // Imported NodeSets carry the argument property as a regular node.
        let child = EditableNode(nodeId: "ns=1;i=201", browseName: "InputArguments",
                                 displayName: "InputArguments", nodeClass: .variable)
        child.parentNodeId = "ns=1;i=200"
        child.dataType = "i=296"
        child.valueRank = 1
        child.references = [EditableReference(referenceType: "HasProperty", isForward: false,
                                              targetNodeId: "ns=1;i=200")]
        nodeSet.nodes = [method, child]

        let xml = nodeSet.exportToXML()

        XCTAssertEqual(xml.components(separatedBy: "BrowseName=\"InputArguments\"").count - 1, 1,
                       "InputArguments must be emitted once (else BadBrowseNameDuplicated)")
        XCTAssertFalse(xml.contains("s=i_200_InputArguments"),
                       "No synthesized property when the NodeSet already contains one")
        XCTAssertEqual(xml.components(separatedBy: ">ns=1;i=201</Reference>").count - 1, 1,
                       "Method must reference the existing property exactly once")
        // The existing node's Value is rebuilt from the method's argument list.
        XCTAssertTrue(xml.contains("<uax:Name>speed</uax:Name>"))
    }

    func test_method_without_argument_child_synthesizes_property_once() {
        let nodeSet = EditableNodeSet(name: "SynthArgs", namespaceUri: "http://test.local/")
        let method = EditableNode(nodeId: "ns=1;i=300", browseName: "1:Run",
                                  displayName: "Run", nodeClass: .method)
        method.inputArguments = [EditableArgument(name: "a", dataType: "Int32")]
        nodeSet.nodes = [method]

        let xml = nodeSet.exportToXML()

        XCTAssertEqual(xml.components(separatedBy: "BrowseName=\"InputArguments\"").count - 1, 1)
        XCTAssertEqual(xml.components(separatedBy: ">ns=1;s=i_300_InputArguments</Reference>").count - 1, 1)
    }

    // Values

    func test_value_of_custom_structure_type_is_omitted_with_warning() {
        let nodeSet = EditableNodeSet(name: "CustomValue", namespaceUri: "http://test.local/")
        let dt = EditableNode(nodeId: "ns=1;i=3001", browseName: "1:Point",
                              displayName: "Point", nodeClass: .dataType)
        dt.structureFields = [StructureField(name: "X", dataType: "Double")]
        let variable = EditableNode(nodeId: "ns=1;i=6001", browseName: "1:P",
                                    displayName: "P", nodeClass: .variable)
        variable.dataType = "ns=1;i=3001"
        variable.value = "1,2"
        nodeSet.nodes = [dt, variable]

        let result = NodeSetExporter().export(nodeSet)

        XCTAssertFalse(result.xml.contains("<uax:ns=1"), "Invalid value element name emitted")
        XCTAssertTrue(result.warnings.contains { $0.nodeId == "ns=1;i=6001" })
    }

    func test_value_of_custom_enum_type_uses_int32_element() {
        let nodeSet = EditableNodeSet(name: "EnumValue", namespaceUri: "http://test.local/")
        let dt = EditableNode(nodeId: "ns=1;i=3002", browseName: "1:Mode",
                              displayName: "Mode", nodeClass: .dataType)
        dt.enumValues = [EnumValueEntry(name: "Off", value: 0), EnumValueEntry(name: "On", value: 1)]
        let variable = EditableNode(nodeId: "ns=1;i=6002", browseName: "1:M",
                                    displayName: "M", nodeClass: .variable)
        variable.dataType = "ns=1;i=3002"
        variable.value = "1"
        nodeSet.nodes = [dt, variable]

        let xml = nodeSet.exportToXML()

        XCTAssertTrue(xml.contains("<uax:Int32>1</uax:Int32>"))
    }

    func test_control_characters_are_removed_from_xml() {
        let nodeSet = EditableNodeSet(name: "Ctrl", namespaceUri: "http://test.local/")
        let obj = EditableNode(nodeId: "ns=1;i=400", browseName: "1:A\u{01}B",
                               displayName: "Dis\u{0B}play", nodeClass: .object)
        obj.nodeDescription = "line1\nline2"
        nodeSet.nodes = [obj]

        let xml = nodeSet.exportToXML()

        XCTAssertFalse(xml.unicodeScalars.contains { $0.value < 0x20 && $0 != "\n" && $0 != "\t" && $0 != "\r" })
        XCTAssertTrue(xml.contains("BrowseName=\"1:AB\""))
        XCTAssertTrue(xml.contains("<DisplayName>Display</DisplayName>"))
        XCTAssertTrue(xml.contains("line1\nline2"), "LF in text content is preserved")
    }

    // NodeId.parse

    func test_OPCUANodeId_parse_handles_canonical_forms() {
        XCTAssertEqual(OPCUANodeId.parse("i=42")?.identifier, "42")
        XCTAssertEqual(OPCUANodeId.parse("ns=2;i=84")?.namespaceIndex, 2)
        XCTAssertEqual(OPCUANodeId.parse("ns=1;s=Foo")?.identifierType, .string)
        XCTAssertNil(OPCUANodeId.parse("garbage"))
    }

    // Aliases for standard names

    func test_standardNamesWithoutAlias_getAnAlias() {
        let nodeSet = EditableNodeSet(name: "Alias", namespaceUri: "http://test.local/")
        nodeSet.aliases = []
        let variable = EditableNode(nodeId: "ns=1;i=10", browseName: "1:Title", displayName: "Title", nodeClass: .variable)
        variable.dataType = "LocalizedText"
        variable.references = [
            EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=63"),
            EditableReference(referenceType: "FromState", isForward: true, targetNodeId: "ns=1;i=11")
        ]
        let target = EditableNode(nodeId: "ns=1;i=11", browseName: "1:Idle", displayName: "Idle", nodeClass: .object)
        target.references = [EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=2307")]
        nodeSet.nodes = [variable, target]

        let result = NodeSetExporter().export(nodeSet)

        XCTAssertTrue(result.xml.contains("<Alias Alias=\"LocalizedText\">i=21</Alias>"))
        XCTAssertTrue(result.xml.contains("<Alias Alias=\"FromState\">i=51</Alias>"))
        XCTAssertTrue(result.xml.contains("<Alias Alias=\"HasTypeDefinition\">i=40</Alias>"))
        XCTAssertFalse(result.hasErrors)
    }

    func test_unknownTypeName_isReportedAsError() {
        let nodeSet = EditableNodeSet(name: "Unknown", namespaceUri: "http://test.local/")
        let variable = EditableNode(nodeId: "ns=1;i=10", browseName: "1:X", displayName: "X", nodeClass: .variable)
        variable.dataType = "NoSuchType"
        variable.references = [EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=63")]
        nodeSet.nodes = [variable]

        let result = NodeSetExporter().export(nodeSet)

        XCTAssertTrue(result.warnings.contains { $0.severity == .error && $0.nodeId == "ns=1;i=10" && $0.field == "DataType" })
    }

    // Model URI = namespace table entry

    func test_changingModelUri_updatesNamespaceTable() async throws {
        let nodeSet = EditableNodeSet(name: "Model", namespaceUri: "http://example.org/UA/")
        nodeSet.namespaceUri = "urn:acme:line1"

        let parsed = try await NodeSetParser().parse(xmlString: nodeSet.exportToXML())

        XCTAssertEqual(parsed.models.first?.modelUri, "urn:acme:line1")
        XCTAssertEqual(parsed.namespaceUris.first, "urn:acme:line1")
    }

    // IsAbstract, InverseName order, validation

    func test_variableType_isAbstract_isExported_variableNever() {
        let nodeSet = EditableNodeSet(name: "Abstract", namespaceUri: "http://test.local/")
        let type = EditableNode(nodeId: "ns=1;i=1", browseName: "1:T", displayName: "T", nodeClass: .variableType)
        type.isAbstract = true
        let variable = EditableNode(nodeId: "ns=1;i=2", browseName: "1:V", displayName: "V", nodeClass: .variable)
        variable.isAbstract = true
        nodeSet.nodes = [type, variable]

        let xml = nodeSet.exportToXML()

        XCTAssertTrue(xml.contains("<UAVariableType NodeId=\"ns=1;i=1\"") && xml.contains("IsAbstract=\"true\""))
        let variableTag = xml.components(separatedBy: "<UAVariable NodeId=\"ns=1;i=2\"").last?.components(separatedBy: ">").first ?? ""
        XCTAssertFalse(variableTag.contains("IsAbstract"))
    }

    func test_inverseName_followsReferences() {
        let nodeSet = EditableNodeSet(name: "Ref", namespaceUri: "http://test.local/")
        let ref = EditableNode(nodeId: "ns=1;i=1", browseName: "1:Feeds", displayName: "Feeds", nodeClass: .referenceType)
        ref.inverseName = "FedBy"
        ref.references = [EditableReference(referenceType: "HasSubtype", isForward: false, targetNodeId: "i=32")]
        nodeSet.nodes = [ref]

        let xml = nodeSet.exportToXML()

        let references = xml.range(of: "</References>")?.lowerBound
        let inverse = xml.range(of: "<InverseName>FedBy</InverseName>")?.lowerBound
        XCTAssertNotNil(inverse)
        if let references, let inverse { XCTAssertLessThan(references, inverse, "UANodeSet.xsd order") }
    }

    func test_validator_reportsDuplicateNodeIds_andUnknownNamespaces() {
        let nodeSet = EditableNodeSet(name: "Invalid", namespaceUri: "http://test.local/")
        nodeSet.nodes = [
            EditableNode(nodeId: "ns=1;i=1", browseName: "1:A", displayName: "A", nodeClass: .objectType),
            EditableNode(nodeId: "ns=1;i=1", browseName: "1:B", displayName: "B", nodeClass: .objectType),
            EditableNode(nodeId: "ns=5;i=1", browseName: "5:C", displayName: "C", nodeClass: .objectType)
        ]

        let issues = NodeSetValidator.validate(nodeSet.snapshot())

        XCTAssertTrue(issues.contains { $0.severity == .error && $0.field == "NodeId" && $0.message.contains("ns=1;i=1") })
        XCTAssertTrue(issues.contains { $0.severity == .error && $0.nodeId == "ns=5;i=1" })
        XCTAssertTrue(NodeSetExporter().export(nodeSet).hasErrors, "Export carries the validation result")
    }

    // OptionSet

    func test_optionSet_isExportedPerSpec() async throws {
        let project = NodeSetProject(name: "Opt", namespaceUri: "urn:opt", version: "1.0.0")
        let options = EditableEnumeration(name: "Features", nodeId: "ns=1;i=50", isOptionSet: true)
        options.addValue(EditableEnumValue(name: "Heating", value: 0))
        options.addValue(EditableEnumValue(name: "Cooling", value: 2))
        project.optionSets.append(options)

        let xml = project.toEditableNodeSet().exportToXML()

        XCTAssertTrue(xml.contains("IsOptionSet=\"true\""))
        XCTAssertTrue(xml.contains("<Reference ReferenceType=\"HasSubtype\" IsForward=\"false\">i=7</Reference>"),
                      "OptionSet is a subtype of its UInteger base type")
        XCTAssertTrue(xml.contains("BrowseName=\"OptionSetValues\""))
        XCTAssertFalse(xml.contains("BrowseName=\"EnumStrings\""))
        XCTAssertFalse(xml.contains("BrowseName=\"EnumValues\""))
        // Bits 0 and 2: three entries, bit 1 unused (empty text).
        XCTAssertTrue(xml.contains("ArrayDimensions=\"3\""))

        let parsed = try await NodeSetParser().parse(xmlString: xml)
        let features = try XCTUnwrap(parsed.nodes.first { $0.nodeId == "ns=1;i=50" })
        XCTAssertTrue(features.isOptionSet)
        XCTAssertEqual(features.enumValues.map(\.value), [0, 2])
    }
}
