//
//  NodeSetParserRoundtripTests.swift
//  OPC_playerTests
//
//  parse → export → parse keeps <Value> and <Definition> content, method
//  arguments and the namespace table; unsupported values produce warnings.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class NodeSetParserRoundtripTests: XCTestCase {

    static let sampleXML = """
    <?xml version="1.0" encoding="utf-8"?>
    <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd"
               xmlns:uax="http://opcfoundation.org/UA/2008/02/Types.xsd">
      <NamespaceUris><Uri>http://test.local/Roundtrip/</Uri></NamespaceUris>
      <Models>
        <Model ModelUri="http://test.local/Roundtrip/" Version="1.2.3" PublicationDate="2024-01-01T00:00:00Z">
          <RequiredModel ModelUri="http://opcfoundation.org/UA/" Version="1.05.03" PublicationDate="2023-12-15T00:00:00Z" />
        </Model>
      </Models>
      <Aliases>
        <Alias Alias="HasComponent">i=47</Alias>
        <Alias Alias="HasProperty">i=46</Alias>
        <Alias Alias="HasSubtype">i=45</Alias>
        <Alias Alias="HasTypeDefinition">i=40</Alias>
        <Alias Alias="Organizes">i=35</Alias>
        <Alias Alias="Range">i=884</Alias>
      </Aliases>
      <UADataType NodeId="ns=1;i=3001" BrowseName="1:Point">
        <DisplayName>Point</DisplayName>
        <References><Reference ReferenceType="HasSubtype" IsForward="false">i=22</Reference></References>
        <Definition Name="1:Point">
          <Field Name="X" DataType="i=11"><Description>x coordinate</Description></Field>
          <Field Name="Tags" DataType="i=12" ValueRank="1" ArrayDimensions="0" IsOptional="true" />
        </Definition>
      </UADataType>
      <UADataType NodeId="ns=1;i=3002" BrowseName="1:Mode">
        <DisplayName>Mode</DisplayName>
        <References><Reference ReferenceType="HasSubtype" IsForward="false">i=29</Reference></References>
        <Definition Name="1:Mode">
          <Field Name="Off" Value="0" />
          <Field Name="On" Value="5"><Description>running</Description></Field>
        </Definition>
      </UADataType>
      <UADataType NodeId="ns=1;i=3003" BrowseName="1:Choice">
        <DisplayName>Choice</DisplayName>
        <References><Reference ReferenceType="HasSubtype" IsForward="false">i=12756</Reference></References>
        <Definition Name="1:Choice" IsUnion="true">
          <Field Name="A" DataType="i=6" />
          <Field Name="B" DataType="i=12" />
        </Definition>
      </UADataType>
      <UAObject NodeId="ns=1;i=5001" BrowseName="1:Device">
        <DisplayName>Device</DisplayName>
        <References>
          <Reference ReferenceType="HasTypeDefinition">i=58</Reference>
          <Reference ReferenceType="Organizes" IsForward="false">i=85</Reference>
        </References>
      </UAObject>
      <UAVariable NodeId="ns=1;i=6001" BrowseName="1:Flag" ParentNodeId="ns=1;i=5001" DataType="i=1">
        <DisplayName>Flag</DisplayName>
        <References><Reference ReferenceType="HasComponent" IsForward="false">ns=1;i=5001</Reference></References>
        <Value><uax:Boolean>true</uax:Boolean></Value>
      </UAVariable>
      <UAVariable NodeId="ns=1;i=6002" BrowseName="1:Count" ParentNodeId="ns=1;i=5001" DataType="i=6">
        <DisplayName>Count</DisplayName>
        <Value><uax:Int32>-42</uax:Int32></Value>
      </UAVariable>
      <UAVariable NodeId="ns=1;i=6003" BrowseName="1:Ratio" ParentNodeId="ns=1;i=5001" DataType="i=11">
        <DisplayName>Ratio</DisplayName>
        <Value><uax:Double>3.25</uax:Double></Value>
      </UAVariable>
      <UAVariable NodeId="ns=1;i=6004" BrowseName="1:Label" ParentNodeId="ns=1;i=5001" DataType="i=12">
        <DisplayName>Label</DisplayName>
        <Value><uax:String>  padded, text; &quot;quoted&quot;</uax:String></Value>
      </UAVariable>
      <UAVariable NodeId="ns=1;i=6005" BrowseName="1:Title" ParentNodeId="ns=1;i=5001" DataType="i=21">
        <DisplayName>Title</DisplayName>
        <Value><uax:LocalizedText><uax:Locale>en</uax:Locale><uax:Text>Hello</uax:Text></uax:LocalizedText></Value>
      </UAVariable>
      <UAVariable NodeId="ns=1;i=6006" BrowseName="1:Stamp" ParentNodeId="ns=1;i=5001" DataType="i=13">
        <DisplayName>Stamp</DisplayName>
        <Value><uax:DateTime>2024-05-06T07:08:09Z</uax:DateTime></Value>
      </UAVariable>
      <UAVariable NodeId="ns=1;i=6007" BrowseName="1:Id" ParentNodeId="ns=1;i=5001" DataType="i=14">
        <DisplayName>Id</DisplayName>
        <Value><uax:Guid><uax:String>72962B91-FA75-4AE6-8D28-B404DC7DAF63</uax:String></uax:Guid></Value>
      </UAVariable>
      <UAVariable NodeId="ns=1;i=6008" BrowseName="1:Blob" ParentNodeId="ns=1;i=5001" DataType="i=15">
        <DisplayName>Blob</DisplayName>
        <Value><uax:ByteString>AQID</uax:ByteString></Value>
      </UAVariable>
      <UAVariable NodeId="ns=1;i=6009" BrowseName="1:Ref" ParentNodeId="ns=1;i=5001" DataType="i=17">
        <DisplayName>Ref</DisplayName>
        <Value><uax:NodeId><uax:Identifier>ns=1;i=5001</uax:Identifier></uax:NodeId></Value>
      </UAVariable>
      <UAVariable NodeId="ns=1;i=6010" BrowseName="1:QName" ParentNodeId="ns=1;i=5001" DataType="i=20">
        <DisplayName>QName</DisplayName>
        <Value><uax:QualifiedName><uax:NamespaceIndex>1</uax:NamespaceIndex><uax:Name>Device</uax:Name></uax:QualifiedName></Value>
      </UAVariable>
      <UAVariable NodeId="ns=1;i=6011" BrowseName="1:Values" ParentNodeId="ns=1;i=5001" DataType="i=6" ValueRank="1" ArrayDimensions="3">
        <DisplayName>Values</DisplayName>
        <Value><uax:ListOfInt32><uax:Int32>1</uax:Int32><uax:Int32>2</uax:Int32><uax:Int32>3</uax:Int32></uax:ListOfInt32></Value>
      </UAVariable>
      <UAVariable NodeId="ns=1;i=6012" BrowseName="1:Names" ParentNodeId="ns=1;i=5001" DataType="i=12" ValueRank="1">
        <DisplayName>Names</DisplayName>
        <Value><uax:ListOfString><uax:String>a,b</uax:String><uax:String>c</uax:String></uax:ListOfString></Value>
      </UAVariable>
      <UAVariable NodeId="ns=1;i=6013" BrowseName="1:Ids" ParentNodeId="ns=1;i=5001" DataType="i=17" ValueRank="1">
        <DisplayName>Ids</DisplayName>
        <Value><uax:ListOfNodeId>
          <uax:NodeId><uax:Identifier>ns=1;i=1</uax:Identifier></uax:NodeId>
          <uax:NodeId><uax:Identifier>i=85</uax:Identifier></uax:NodeId>
        </uax:ListOfNodeId></Value>
      </UAVariable>
      <UAVariable NodeId="ns=1;i=6014" BrowseName="1:ModeValue" ParentNodeId="ns=1;i=5001" DataType="ns=1;i=3002">
        <DisplayName>ModeValue</DisplayName>
        <Value><uax:Int32>5</uax:Int32></Value>
      </UAVariable>
      <UAVariable NodeId="ns=1;i=6015" BrowseName="EURange" ParentNodeId="ns=1;i=6003" DataType="Range">
        <DisplayName>EURange</DisplayName>
        <References>
          <Reference ReferenceType="HasProperty" IsForward="false">ns=1;i=6003</Reference>
          <Reference ReferenceType="HasTypeDefinition">i=68</Reference>
        </References>
        <Value>
          <uax:ExtensionObject>
            <uax:TypeId><uax:Identifier>i=885</uax:Identifier></uax:TypeId>
            <uax:Body><uax:Range><uax:Low>0</uax:Low><uax:High>100</uax:High></uax:Range></uax:Body>
          </uax:ExtensionObject>
        </Value>
      </UAVariable>
      <UAVariable NodeId="ns=1;i=6016" BrowseName="1:Position" ParentNodeId="ns=1;i=5001" DataType="ns=1;i=3001">
        <DisplayName>Position</DisplayName>
        <Value>
          <uax:ExtensionObject>
            <uax:TypeId><uax:Identifier>ns=1;i=5003</uax:Identifier></uax:TypeId>
            <uax:Body><Point><X>1</X></Point></uax:Body>
          </uax:ExtensionObject>
        </Value>
      </UAVariable>
      <UAMethod NodeId="ns=1;i=7001" BrowseName="1:Start" ParentNodeId="ns=1;i=5001">
        <DisplayName>Start</DisplayName>
        <References>
          <Reference ReferenceType="HasComponent" IsForward="false">ns=1;i=5001</Reference>
          <Reference ReferenceType="HasProperty">ns=1;i=6101</Reference>
        </References>
      </UAMethod>
      <UAVariable NodeId="ns=1;i=6101" BrowseName="InputArguments" ParentNodeId="ns=1;i=7001" DataType="i=296" ValueRank="1" ArrayDimensions="2">
        <DisplayName>InputArguments</DisplayName>
        <References>
          <Reference ReferenceType="HasProperty" IsForward="false">ns=1;i=7001</Reference>
          <Reference ReferenceType="HasTypeDefinition">i=68</Reference>
        </References>
        <Value>
          <uax:ListOfExtensionObject>
            <uax:ExtensionObject>
              <uax:TypeId><uax:Identifier>i=297</uax:Identifier></uax:TypeId>
              <uax:Body><uax:Argument>
                <uax:Name>Speed</uax:Name>
                <uax:DataType><uax:Identifier>i=11</uax:Identifier></uax:DataType>
                <uax:ValueRank>-1</uax:ValueRank>
                <uax:ArrayDimensions />
                <uax:Description><uax:Text>rpm</uax:Text></uax:Description>
              </uax:Argument></uax:Body>
            </uax:ExtensionObject>
            <uax:ExtensionObject>
              <uax:TypeId><uax:Identifier>i=297</uax:Identifier></uax:TypeId>
              <uax:Body><uax:Argument>
                <uax:Name>Tags</uax:Name>
                <uax:DataType><uax:Identifier>i=12</uax:Identifier></uax:DataType>
                <uax:ValueRank>1</uax:ValueRank>
                <uax:ArrayDimensions><uax:UInt32>2</uax:UInt32></uax:ArrayDimensions>
              </uax:Argument></uax:Body>
            </uax:ExtensionObject>
          </uax:ListOfExtensionObject>
        </Value>
      </UAVariable>
    </UANodeSet>
    """

    private func parse(_ xml: String) async throws -> NodeSetParser.ParsedNodeSet {
        try await NodeSetParser().parse(xmlString: xml)
    }

    private func node(_ id: String, in set: NodeSetParser.ParsedNodeSet) -> NodeSetParser.UANode? {
        set.nodes.first { $0.nodeId == id }
    }

    // Import

    func test_parse_readsScalarAndArrayValues() async throws {
        let parsed = try await parse(Self.sampleXML)

        XCTAssertEqual(node("ns=1;i=6001", in: parsed)?.value, "true")
        XCTAssertEqual(node("ns=1;i=6002", in: parsed)?.value, "-42")
        XCTAssertEqual(node("ns=1;i=6003", in: parsed)?.value, "3.25")
        XCTAssertEqual(node("ns=1;i=6004", in: parsed)?.value, "  padded, text; \"quoted\"")
        XCTAssertEqual(node("ns=1;i=6005", in: parsed)?.value, "Hello")
        XCTAssertEqual(node("ns=1;i=6006", in: parsed)?.value, "2024-05-06T07:08:09Z")
        XCTAssertEqual(node("ns=1;i=6007", in: parsed)?.value, "72962B91-FA75-4AE6-8D28-B404DC7DAF63")
        XCTAssertEqual(node("ns=1;i=6008", in: parsed)?.value, "AQID")
        XCTAssertEqual(node("ns=1;i=6009", in: parsed)?.value, "ns=1;i=5001")
        XCTAssertEqual(node("ns=1;i=6010", in: parsed)?.value, "1:Device")
        XCTAssertEqual(node("ns=1;i=6011", in: parsed)?.value, "1, 2, 3")
        XCTAssertEqual(NodeSetValueFormat.splitList(node("ns=1;i=6012", in: parsed)?.value ?? ""), ["a,b", "c"])
        XCTAssertEqual(NodeSetValueFormat.splitList(node("ns=1;i=6013", in: parsed)?.value ?? "", allowSemicolon: false),
                       ["ns=1;i=1", "i=85"])
        XCTAssertEqual(node("ns=1;i=6014", in: parsed)?.value, "5")
        XCTAssertEqual(node("ns=1;i=6015", in: parsed)?.value, "0..100")
        XCTAssertEqual(node("ns=1;i=6011", in: parsed)?.arrayDimensions, "3")
    }

    func test_parse_readsDefinitions() async throws {
        let parsed = try await parse(Self.sampleXML)

        let point = try XCTUnwrap(node("ns=1;i=3001", in: parsed))
        XCTAssertEqual(point.structureFields.map(\.name), ["X", "Tags"])
        XCTAssertEqual(point.structureFields.first?.description, "x coordinate")
        XCTAssertEqual(point.structureFields.last?.valueRank, 1)
        XCTAssertEqual(point.structureFields.last?.isOptional, true)
        XCTAssertFalse(point.isUnion)

        let mode = try XCTUnwrap(node("ns=1;i=3002", in: parsed))
        XCTAssertEqual(mode.enumValues.map(\.name), ["Off", "On"])
        XCTAssertEqual(mode.enumValues.map(\.value), [0, 5])
        XCTAssertEqual(mode.enumValues.last?.description, "running")

        XCTAssertEqual(node("ns=1;i=3003", in: parsed)?.isUnion, true)
    }

    func test_parse_attachesMethodArguments_andModelVersion() async throws {
        let parsed = try await parse(Self.sampleXML)

        let start = try XCTUnwrap(node("ns=1;i=7001", in: parsed))
        XCTAssertEqual(start.inputArguments.map(\.name), ["Speed", "Tags"])
        XCTAssertEqual(start.inputArguments.last?.arrayDimensions, "2")
        XCTAssertEqual(start.inputArguments.first?.description, "rpm")
        // RequiredModel must not overwrite the Model's own attributes.
        XCTAssertEqual(parsed.models.first?.modelUri, "http://test.local/Roundtrip/")
        XCTAssertEqual(parsed.models.first?.version, "1.2.3")
    }

    func test_parse_warnsInsteadOfSilentlyDroppingComplexValues() async throws {
        let parsed = try await parse(Self.sampleXML)

        XCTAssertNil(node("ns=1;i=6016", in: parsed)?.value)
        XCTAssertEqual(parsed.warnings.count, 1)
        XCTAssertEqual(parsed.warnings.first?.nodeId, "ns=1;i=6016")
        XCTAssertEqual(parsed.warnings.first?.isPassthrough, true, "The value is kept verbatim, not dropped")
    }

    func test_parse_legacyEnumStringsPopulateEnumValues() async throws {
        let xml = """
        <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd" xmlns:uax="http://opcfoundation.org/UA/2008/02/Types.xsd">
          <NamespaceUris><Uri>urn:legacy</Uri></NamespaceUris>
          <UADataType NodeId="ns=1;i=10" BrowseName="1:Legacy">
            <DisplayName>Legacy</DisplayName>
            <References><Reference ReferenceType="i=45" IsForward="false">i=29</Reference></References>
          </UADataType>
          <UAVariable NodeId="ns=1;i=11" BrowseName="EnumStrings" ParentNodeId="ns=1;i=10" DataType="i=21" ValueRank="1">
            <DisplayName>EnumStrings</DisplayName>
            <Value><uax:ListOfLocalizedText>
              <uax:LocalizedText><uax:Text>Idle</uax:Text></uax:LocalizedText>
              <uax:LocalizedText><uax:Text>Busy</uax:Text></uax:LocalizedText>
            </uax:ListOfLocalizedText></Value>
          </UAVariable>
        </UANodeSet>
        """
        let parsed = try await parse(xml)
        let legacy = try XCTUnwrap(node("ns=1;i=10", in: parsed))
        XCTAssertEqual(legacy.enumValues.map(\.name), ["Idle", "Busy"])
        XCTAssertEqual(legacy.enumValues.map(\.value), [0, 1])
    }

    // Round trip

    func test_roundtrip_preservesValuesDefinitionsAndArguments() async throws {
        let first = try await parse(Self.sampleXML)
        let editable = EditableNodeSet.imported(from: first)
        let xml = editable.exportToXML()
        let second = try await parse(xml)

        XCTAssertEqual(second.namespaceUris, first.namespaceUris, "Namespace table must survive the round trip")

        for original in first.nodes {
            guard let copy = node(original.nodeId, in: second) else {
                XCTFail("Node \(original.nodeId) lost in round trip")
                continue
            }
            XCTAssertEqual(copy.value, original.value, "Value of \(original.nodeId)")
            XCTAssertEqual(copy.structureFields.map(\.name), original.structureFields.map(\.name))
            XCTAssertEqual(copy.structureFields.map(\.dataType), original.structureFields.map(\.dataType))
            XCTAssertEqual(copy.structureFields.map(\.valueRank), original.structureFields.map(\.valueRank))
            XCTAssertEqual(copy.structureFields.map(\.isOptional), original.structureFields.map(\.isOptional))
            XCTAssertEqual(copy.structureFields.map(\.description), original.structureFields.map(\.description))
            XCTAssertEqual(copy.enumValues, original.enumValues, "Enum values of \(original.nodeId)")
            XCTAssertEqual(copy.isUnion, original.isUnion)
            XCTAssertEqual(copy.inputArguments.map(\.name), original.inputArguments.map(\.name))
            XCTAssertEqual(copy.inputArguments.map(\.dataType), original.inputArguments.map(\.dataType))
            XCTAssertEqual(copy.inputArguments.map(\.valueRank), original.inputArguments.map(\.valueRank))
            XCTAssertEqual(copy.inputArguments.map(\.arrayDimensions), original.inputArguments.map(\.arrayDimensions))
        }

        // The imported InputArguments node is reused, not duplicated.
        XCTAssertEqual(xml.components(separatedBy: "BrowseName=\"InputArguments\"").count - 1, 1)
        XCTAssertTrue(second.warnings.filter { !$0.isPassthrough }.isEmpty, "Re-import of the export must not drop anything")
        // Values the editor cannot show (custom structure, locale) are written back verbatim.
        XCTAssertTrue(xml.contains("<uax:Body><Point><X>1</X></Point></uax:Body>"))
        XCTAssertTrue(xml.contains("<uax:Locale>en</uax:Locale><uax:Text>Hello</uax:Text>"))
        XCTAssertTrue(xml.contains("PublicationDate=\"2024-01-01T00:00:00Z\""), "Model PublicationDate is kept")
    }

    // Value string format

    func test_valueFormat_quotesAndSplitsLosslessly() {
        let items = ["plain", "with, comma", "semi;colon", "\"quote\"", " edge ", ""]
        let joined = NodeSetValueFormat.joinList(items)
        XCTAssertEqual(NodeSetValueFormat.splitList(joined), items)
        XCTAssertEqual(NodeSetValueFormat.splitList("1; 2 ,3"), ["1", "2", "3"], "Legacy separators still work")
        XCTAssertEqual(NodeSetValueFormat.parseRange("-1.5 .. 20")?.low, "-1.5")
        XCTAssertNil(NodeSetValueFormat.parseRange("abc..1"))
    }

    // Lossless round trip of attributes, locales and unmodeled elements

    static let richXML = """
    <?xml version="1.0" encoding="utf-8"?>
    <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd"
               xmlns:uax="http://opcfoundation.org/UA/2008/02/Types.xsd">
      <NamespaceUris><Uri>http://opcfoundation.org/UA/DI/</Uri><Uri>urn:rich</Uri></NamespaceUris>
      <Models>
        <Model ModelUri="urn:rich" Version="2.0" PublicationDate="2022-03-04T05:06:07Z">
          <RequiredModel ModelUri="http://opcfoundation.org/UA/DI/" Version="1.04" />
        </Model>
        <Model ModelUri="urn:rich:extra" Version="0.1" />
      </Models>
      <Aliases>
        <Alias Alias="HasComponent">i=47</Alias>
        <Alias Alias="HasProperty">i=46</Alias>
        <Alias Alias="HasModellingRule">i=37</Alias>
        <Alias Alias="HasTypeDefinition">i=40</Alias>
        <Alias Alias="HasSubtype">i=45</Alias>
      </Aliases>
      <Extensions><Extension><ModelInfo Tool="UaModeler" /></Extension></Extensions>
      <UAObjectType NodeId="ns=2;i=1" BrowseName="2:PumpType" IsAbstract="1" WriteMask="4" SymbolicName="Pump_Type">
        <DisplayName Locale="en">Pump</DisplayName>
        <DisplayName Locale="de">Pumpe</DisplayName>
        <Description Locale="en">A pump</Description>
        <Category>Pumps</Category>
        <Documentation>https://example.org/pump</Documentation>
        <References>
          <Reference ReferenceType="HasSubtype" IsForward="0">i=58</Reference>
          <Reference ReferenceType="HasComponent">ns=2;i=2</Reference>
        </References>
        <RolePermissions><RolePermission Permissions="1">i=15656</RolePermission></RolePermissions>
        <Extensions><Extension><Note>kept</Note></Extension></Extensions>
      </UAObjectType>
      <UAVariable NodeId="ns=2;i=2" BrowseName="2:Speed" ParentNodeId="ns=2;i=1" DataType="Double"
                  AccessRestrictions="2" Historizing="1" ReleaseStatus="Deprecated" UserWriteMask="2">
        <DisplayName>Speed</DisplayName>
        <References>
          <Reference ReferenceType="HasComponent" IsForward="0">ns=2;i=1</Reference>
          <Reference ReferenceType="HasTypeDefinition">i=2368</Reference>
          <Reference ReferenceType="i=37">i=78</Reference>
        </References>
      </UAVariable>
      <UAVariable NodeId="ns=2;i=3" BrowseName="EngineeringUnits" ParentNodeId="ns=2;i=2" DataType="i=887">
        <DisplayName>EngineeringUnits</DisplayName>
        <References><Reference ReferenceType="HasProperty" IsForward="false">ns=2;i=2</Reference></References>
        <Value>
          <ExtensionObject xmlns="http://opcfoundation.org/UA/2008/02/Types.xsd">
            <TypeId><Identifier>i=888</Identifier></TypeId>
            <Body><EUInformation><NamespaceUri>http://www.opcfoundation.org/UA/units/un/cefact</NamespaceUri><UnitId>5067858</UnitId><DisplayName><Locale>en</Locale><Text>rpm</Text></DisplayName></EUInformation></Body>
          </ExtensionObject>
        </Value>
      </UAVariable>
      <UAMethod NodeId="ns=2;i=4" BrowseName="2:Start" ParentNodeId="ns=2;i=1" MethodDeclarationId="ns=1;i=6001">
        <DisplayName>Start</DisplayName>
        <References><Reference ReferenceType="HasComponent" IsForward="false">ns=2;i=1</Reference></References>
      </UAMethod>
      <UAVariableType NodeId="ns=2;i=5" BrowseName="2:AbstractValue" DataType="Double" ValueRank="-2" IsAbstract="true">
        <DisplayName>AbstractValue</DisplayName>
        <References><Reference ReferenceType="HasSubtype" IsForward="false">i=63</Reference></References>
      </UAVariableType>
      <UADataType NodeId="ns=2;i=6" BrowseName="2:Features">
        <DisplayName>Features</DisplayName>
        <References><Reference ReferenceType="HasSubtype" IsForward="false">i=7</Reference></References>
        <Definition Name="2:Features" IsOptionSet="true">
          <Field Name="Heating" Value="0" />
          <Field Name="Cooling" Value="3" />
        </Definition>
      </UADataType>
    </UANodeSet>
    """

    func test_roundtrip_keepsAttributesLocalesAndUnmodeledElements() async throws {
        let first = try await parse(Self.richXML)
        let editable = EditableNodeSet.imported(from: first)
        let xml = editable.exportToXML()
        let second = try await parse(xml)

        let type = try XCTUnwrap(node("ns=2;i=1", in: second))
        XCTAssertTrue(type.isAbstract, "IsAbstract=\"1\" is xs:boolean true")
        XCTAssertEqual(type.writeMask, 4)
        XCTAssertEqual(type.symbolicName, "Pump_Type")
        XCTAssertEqual(type.displayNames, [NodeSetLocalizedEntry(locale: "en", text: "Pump"),
                                           NodeSetLocalizedEntry(locale: "de", text: "Pumpe")])
        XCTAssertEqual(type.descriptions.first?.locale, "en")
        XCTAssertEqual(type.rawElements.map(\.name), ["Category", "Documentation", "RolePermissions", "Extensions"])
        XCTAssertTrue(type.references.contains { !$0.isForward && $0.targetNodeId == "i=58" },
                      "IsForward=\"0\" stays an inverse reference")

        let speed = try XCTUnwrap(node("ns=2;i=2", in: second))
        XCTAssertTrue(speed.historizing)
        XCTAssertEqual(speed.releaseStatus, "Deprecated")
        XCTAssertEqual(speed.userWriteMask, 2)
        XCTAssertEqual(speed.extraAttributes, [NodeSetXMLAttribute(name: "AccessRestrictions", value: "2")])
        XCTAssertFalse(speed.references.first { $0.targetNodeId == "ns=2;i=1" }?.isForward ?? true)

        XCTAssertEqual(node("ns=2;i=4", in: second)?.methodDeclarationId, "ns=1;i=6001")
        XCTAssertEqual(node("ns=2;i=5", in: second)?.isAbstract, true, "IsAbstract of a VariableType is exported")

        // EUInformation (not editable) survives verbatim, incl. its namespace declaration.
        XCTAssertTrue(xml.contains("<UnitId>5067858</UnitId>"))
        XCTAssertTrue(xml.contains("<ExtensionObject xmlns=\"http://opcfoundation.org/UA/2008/02/Types.xsd\">"))
        XCTAssertNotNil(node("ns=2;i=3", in: second)?.rawValueXml)

        // Models, NodeSet extensions and the model namespace.
        XCTAssertEqual(second.models.map(\.modelUri), ["urn:rich", "urn:rich:extra"])
        XCTAssertEqual(second.models.first?.publicationDate, "2022-03-04T05:06:07Z")
        XCTAssertEqual(second.models.first?.requiredModels.map(\.modelUri), ["http://opcfoundation.org/UA/DI/"])
        XCTAssertEqual(second.namespaceUris, ["http://opcfoundation.org/UA/DI/", "urn:rich"])
        XCTAssertTrue(second.extensionsXml?.contains("UaModeler") == true)
        XCTAssertEqual(editable.modelNamespaceIndex, 2, "Model URI is the second table entry")
        XCTAssertEqual(editable.namespaceUri, "urn:rich")

        // OptionSet definition (bit positions) is imported, not dropped.
        let features = try XCTUnwrap(node("ns=2;i=6", in: second))
        XCTAssertTrue(features.isOptionSet)
        XCTAssertEqual(features.enumValues.map(\.value), [0, 3])
        XCTAssertTrue(second.warnings.filter { !$0.isPassthrough }.isEmpty)
    }

    func test_modellingRule_isAdopted_andWrittenOnce() async throws {
        let editable = EditableNodeSet.imported(from: try await parse(Self.richXML))
        let speed = try XCTUnwrap(editable.nodes.first { $0.nodeId == "ns=2;i=2" })
        XCTAssertEqual(speed.modellingRule, .mandatory, "ReferenceType=\"i=37\" is recognized")
        XCTAssertFalse(speed.references.contains { $0.referenceType == "i=37" })

        speed.modellingRule = .optional
        let xml = editable.exportToXML()
        let speedXml = try XCTUnwrap(xml.components(separatedBy: "<UAVariable NodeId=\"ns=2;i=2\"").last?
            .components(separatedBy: "</UAVariable>").first)
        XCTAssertEqual(speedXml.components(separatedBy: "ReferenceType=\"HasModellingRule\"").count - 1, 1)
        XCTAssertTrue(speedXml.contains(">i=80</Reference>"))
        XCTAssertFalse(speedXml.contains(">i=78</Reference>"))
    }

    func test_xsBooleanOneAndZero_areRead() async throws {
        let xml = """
        <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd">
          <NamespaceUris><Uri>urn:b</Uri></NamespaceUris>
          <UADataType NodeId="ns=1;i=1" BrowseName="1:S" IsAbstract="1">
            <DisplayName>S</DisplayName>
            <References><Reference ReferenceType="i=45" IsForward="0">i=22</Reference></References>
            <Definition Name="1:S" IsUnion="0"><Field Name="A" DataType="i=6" IsOptional="1" /></Definition>
          </UADataType>
          <UAReferenceType NodeId="ns=1;i=2" BrowseName="1:R" Symmetric="1">
            <DisplayName>R</DisplayName>
          </UAReferenceType>
        </UANodeSet>
        """
        let parsed = try await parse(xml)
        let type = try XCTUnwrap(node("ns=1;i=1", in: parsed))
        XCTAssertTrue(type.isAbstract)
        XCTAssertEqual(type.references.first?.isForward, false)
        XCTAssertEqual(type.structureFields.first?.isOptional, true)
        XCTAssertFalse(type.isUnion)
        XCTAssertEqual(node("ns=1;i=2", in: parsed)?.symmetric, true)
    }

    // ValueRank -2 / -3: explicit array flag instead of a comma heuristic

    func test_valueRankAny_scalarWithSeparators_staysScalar() async throws {
        let xml = """
        <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd" xmlns:uax="http://opcfoundation.org/UA/2008/02/Types.xsd">
          <NamespaceUris><Uri>urn:v</Uri></NamespaceUris>
          <UAVariable NodeId="ns=1;i=1" BrowseName="1:Label" DataType="i=12" ValueRank="-2">
            <DisplayName>Label</DisplayName>
            <Value><uax:String>Pumpe 1; Halle B, Nord</uax:String></Value>
          </UAVariable>
          <UAVariable NodeId="ns=1;i=2" BrowseName="1:One" DataType="i=6" ValueRank="-3">
            <DisplayName>One</DisplayName>
            <Value><uax:ListOfInt32><uax:Int32>7</uax:Int32></uax:ListOfInt32></Value>
          </UAVariable>
        </UANodeSet>
        """
        let editable = EditableNodeSet.imported(from: try await parse(xml))
        let label = try XCTUnwrap(editable.nodes.first { $0.nodeId == "ns=1;i=1" })
        XCTAssertEqual(label.value, "Pumpe 1; Halle B, Nord", "No quoting convention any more")
        XCTAssertFalse(label.valueIsArray)
        XCTAssertTrue(try XCTUnwrap(editable.nodes.first { $0.nodeId == "ns=1;i=2" }).valueIsArray)

        // Edited (no raw passthrough): still scalar / still a list.
        label.value = "Pumpe 2; Halle C, Süd"
        editable.nodes.first { $0.nodeId == "ns=1;i=2" }?.value = "8"
        let out = editable.exportToXML()
        XCTAssertTrue(out.contains("<uax:String>Pumpe 2; Halle C, Süd</uax:String>"))
        XCTAssertFalse(out.contains("<uax:ListOfString>"))
        XCTAssertTrue(out.contains("<uax:ListOfInt32>"))

        let source = CppCodeGenerator().generate(from: editable).sourceFile.content
        XCTAssertTrue(source.contains("UA_Variant_setScalar(&attr.value, &value, &UA_TYPES[UA_TYPES_STRING]);"))
    }

    // Namespace declarations on <Value>

    func test_valueNamespaceDeclarations_onTheValueElement_survive() async throws {
        for declaration in ["xmlns:t=\"http://opcfoundation.org/UA/2008/02/Types.xsd\"",
                            "xmlns=\"http://opcfoundation.org/UA/2008/02/Types.xsd\""] {
            let prefix = declaration.hasPrefix("xmlns:t") ? "t:" : ""
            let xml = """
            <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd">
              <NamespaceUris><Uri>urn:v</Uri></NamespaceUris>
              <UAVariable NodeId="ns=1;i=1" BrowseName="1:Range" DataType="i=884">
                <DisplayName>Range</DisplayName>
                <Value \(declaration)><\(prefix)ExtensionObject><\(prefix)TypeId><\(prefix)Identifier>i=886</\(prefix)Identifier></\(prefix)TypeId><\(prefix)Body><\(prefix)Range><\(prefix)Low>1</\(prefix)Low><\(prefix)High>9</\(prefix)High></\(prefix)Range></\(prefix)Body></\(prefix)ExtensionObject></Value>
              </UAVariable>
            </UANodeSet>
            """
            let first = try await parse(xml)
            let exported = EditableNodeSet.imported(from: first).exportToXML()
            // Well-formed and namespace-correct: the re-import reads the same value.
            let second = try await parse(exported)
            XCTAssertEqual(node("ns=1;i=1", in: second)?.value, node("ns=1;i=1", in: first)?.value, declaration)
            XCTAssertNotNil(node("ns=1;i=1", in: first)?.value, declaration)
            XCTAssertTrue(exported.contains("<\(prefix)ExtensionObject xmlns\(prefix.isEmpty ? "" : ":t")=\"http://opcfoundation.org/UA/2008/02/Types.xsd\">"),
                          "The declaration moves onto the written child (\(declaration))")
        }
    }

    // Model attributes

    func test_modelAndRequiredModel_keepXmlSchemaUri() async throws {
        let xml = """
        <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd">
          <NamespaceUris><Uri>urn:m</Uri><Uri>urn:other</Uri></NamespaceUris>
          <Models>
            <Model ModelUri="urn:m" XmlSchemaUri="urn:m/Types.xsd" Version="1.0" PublicationDate="2022-11-03T00:00:00Z">
              <RequiredModel ModelUri="http://opcfoundation.org/UA/" XmlSchemaUri="http://opcfoundation.org/UA/2008/02/Types.xsd" Version="1.05.01" />
            </Model>
            <Model ModelUri="urn:other" XmlSchemaUri="urn:other/Types.xsd" />
          </Models>
        </UANodeSet>
        """
        let second = try await parse(EditableNodeSet.imported(from: try await parse(xml)).exportToXML())

        XCTAssertEqual(second.models.first?.extraAttributes, [NodeSetXMLAttribute(name: "XmlSchemaUri", value: "urn:m/Types.xsd")])
        XCTAssertEqual(second.models.first?.requiredModels.first?.extraAttributes,
                       [NodeSetXMLAttribute(name: "XmlSchemaUri", value: "http://opcfoundation.org/UA/2008/02/Types.xsd")])
        XCTAssertEqual(second.models.last?.extraAttributes, [NodeSetXMLAttribute(name: "XmlSchemaUri", value: "urn:other/Types.xsd")])
    }

    // Real companion specification

    /// Opc.Ua.Di.NodeSet2.xml from the open62541 dependency (ua-nodeset).
    private var diNodeSetURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Dependencies/open62541/deps/ua-nodeset/DI/Opc.Ua.Di.NodeSet2.xml")
    }

    func test_roundtrip_ofTheDINodeSet_isLossless() async throws {
        let url = diNodeSetURL
        try XCTSkipUnless(FileManager.default.isReadableFile(atPath: url.path),
                          "ua-nodeset dependency not readable at \(url.path)")
        let first = try await NodeSetParser().parse(fileURL: url)
        let xml = EditableNodeSet.imported(from: first).exportToXML()
        let second = try await parse(xml)

        XCTAssertEqual(second.namespaceUris, first.namespaceUris)
        XCTAssertEqual(second.models.map(\.modelUri), first.models.map(\.modelUri))
        XCTAssertEqual(second.models.map(\.version), first.models.map(\.version))
        XCTAssertEqual(second.models.map(\.publicationDate), first.models.map(\.publicationDate))
        XCTAssertEqual(second.models.map(\.extraAttributes), first.models.map(\.extraAttributes))
        XCTAssertEqual(second.models.first?.requiredModels.map(\.modelUri), first.models.first?.requiredModels.map(\.modelUri))
        XCTAssertEqual(second.models.first?.requiredModels.map(\.extraAttributes),
                       first.models.first?.requiredModels.map(\.extraAttributes))
        XCTAssertEqual(Set(second.aliasList.map { "\($0.name)=\($0.nodeId)" }),
                       Set(first.aliasList.map { "\($0.name)=\($0.nodeId)" }))
        XCTAssertEqual(Set(second.nodes.map(\.nodeId)), Set(first.nodes.map(\.nodeId)))
        XCTAssertTrue(second.warnings.filter { !$0.isPassthrough }.isEmpty)

        func resolve(_ id: String?, _ set: NodeSetParser.ParsedNodeSet) -> String {
            guard let id else { return "" }
            return set.aliases[id] ?? id
        }
        func references(_ node: NodeSetParser.UANode, _ set: NodeSetParser.ParsedNodeSet) -> Set<String> {
            Set(node.references.map { "\(resolve($0.referenceType, set))|\($0.isForward)|\(resolve($0.targetNodeId, set))" })
        }
        var mismatches: [String] = []
        for original in first.nodes {
            guard let copy = node(original.nodeId, in: second) else { continue }
            let pairs: [(String, String, String)] = [
                ("NodeClass", original.nodeClass, copy.nodeClass),
                ("BrowseName", original.browseName, copy.browseName),
                ("DisplayName", "\(original.displayNames)", "\(copy.displayNames)"),
                ("Description", "\(original.descriptions)", "\(copy.descriptions)"),
                ("DataType", resolve(original.dataType, first), resolve(copy.dataType, second)),
                ("ValueRank", "\(original.valueRank ?? -1)", "\(copy.valueRank ?? -1)"),
                ("ArrayDimensions", original.arrayDimensions ?? "", copy.arrayDimensions ?? ""),
                ("IsAbstract", "\(original.isAbstract)", "\(copy.isAbstract)"),
                ("Value", original.value ?? "", copy.value ?? ""),
                ("SymbolicName", original.symbolicName ?? "", copy.symbolicName ?? ""),
                ("AccessLevel", "\(original.accessLevel ?? 1)", "\(copy.accessLevel ?? 1)"),
                ("WriteMask", "\(original.writeMask ?? 0)", "\(copy.writeMask ?? 0)"),
                ("References", "\(references(original, first).sorted())", "\(references(copy, second).sorted())")
            ]
            for (field, lhs, rhs) in pairs where lhs != rhs {
                mismatches.append("\(original.nodeId) \(field): \(lhs) != \(rhs)")
            }
        }
        XCTAssertTrue(mismatches.isEmpty, mismatches.prefix(20).joined(separator: "\n"))
    }

    // Errors and cancellation

    func test_syntaxError_reportsLineAndColumn() async {
        let xml = "<UANodeSet xmlns=\"http://opcfoundation.org/UA/2011/03/UANodeSet.xsd\">\n<UAObject NodeId=\"i=1\">\n<Bad attr=x>\n</UANodeSet>"
        do {
            _ = try await parse(xml)
            XCTFail("Broken XML must not parse")
        } catch let NodeSetParser.ParseError.xmlSyntax(line, column, _) {
            XCTAssertEqual(line, 3)
            XCTAssertGreaterThan(column, 0)
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func test_cancelledImport_throwsCancellationError() async {
        var xml = "<UANodeSet xmlns=\"http://opcfoundation.org/UA/2011/03/UANodeSet.xsd\"><NamespaceUris><Uri>urn:c</Uri></NamespaceUris>"
        for i in 0..<5000 {
            xml += "<UAObject NodeId=\"ns=1;i=\(i)\" BrowseName=\"1:N\(i)\"><DisplayName>N</DisplayName></UAObject>"
        }
        xml += "</UANodeSet>"
        let input = xml
        let task = Task { try await NodeSetParser().parse(xmlString: input) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("A cancelled import must not complete")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }
}
