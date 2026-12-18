//
//  DictionaryTypeConverterTests.swift
//  OPC_playerTests
//
//  UA 1.03 binary dictionaries: recursion, unions, bit masks, enum widths,
//  OptionSets and imported namespaces
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class DictionaryTypeConverterTests: XCTestCase {

    private func dictionary(_ body: String, target: String = "urn:test", extra: String = "") -> BinaryDictionary? {
        BinaryDictionary.parse(Data("""
        <opc:TypeDictionary xmlns:opc="http://opcfoundation.org/BinarySchema/" xmlns:ua="http://opcfoundation.org/UA/" \
        xmlns:tns="\(target)" \(extra) TargetNamespace="\(target)">
        \(body)
        </opc:TypeDictionary>
        """.utf8))
    }

    /// Converts `root` and returns a codec over the result plus all definitions.
    private func convert(_ root: String, in dict: BinaryDictionary, imports: [String: BinaryDictionary] = [:])
        -> (CustomDataTypeDefinition?, [CustomDataTypeDefinition], StructureCodec) {
        let main = DictionaryTypeConverter.Source(key: "d1", dictionary: dict)
        var sources = [dict.targetNamespace: main]
        for (uri, imported) in imports { sources[uri] = .init(key: "d-\(uri)", dictionary: imported) }
        var converter = DictionaryTypeConverter(sources: sources, knownIds: [:], existing: [],
                                                namespaceZeroIds: CustomTypeRegistry.namespaceZeroIds)
        let def = converter.convertRoot(root, in: main, dataTypeId: "ns=2;i=1",
                                        name: root, encodingId: "ns=2;i=2")
        let all = converter.definitions + (def.map { [$0] } ?? [])
        var layouts: [String: ResolvedDataType] = [:]
        for id in 1...25 { layouts["i=\(id)"] = .builtin(UInt8(id)) }
        layouts["i=257"] = .builtin(6)
        var byId: [String: CustomDataTypeDefinition] = [:]
        for d in all {
            byId[d.dataTypeId] = d
            if let base = d.optionSetBase { layouts[d.dataTypeId] = .builtin(base) }
            else { layouts[d.dataTypeId] = d.isEnumeration ? .enumeration(d.dataTypeId) : .structure(d.dataTypeId) }
        }
        return (def, all, StructureCodec(definition: { byId[$0] }, layout: { layouts[$0] }))
    }

    func test_parser_readsNamespacesEnumWidthAndOptionSets() throws {
        let dict = try XCTUnwrap(dictionary("""
        <opc:Import Namespace="http://opcfoundation.org/UA/" />
        <opc:EnumeratedType Name="Small" LengthInBits="8"><opc:EnumeratedValue Name="A" Value="1" /></opc:EnumeratedType>
        <opc:EnumeratedType Name="Flags" LengthInBits="16" IsOptionSet="true">
          <opc:EnumeratedValue Name="First" Value="1" /><opc:EnumeratedValue Name="Third" Value="4" />
        </opc:EnumeratedType>
        """, extra: "xmlns:di=\"http://opcfoundation.org/UA/DI/\""))
        XCTAssertEqual(dict.targetNamespace, "urn:test")
        XCTAssertEqual(dict.prefixes["di"], "http://opcfoundation.org/UA/DI/")
        XCTAssertEqual(dict.imports, ["http://opcfoundation.org/UA/"])
        XCTAssertEqual(dict.enumInfo["Small"]?.lengthInBits, 8)
        XCTAssertEqual(dict.enumInfo["Flags"]?.isOptionSet, true)
    }

    func test_selfReferencingType_terminatesAndDecodes() throws {
        let dict = try XCTUnwrap(dictionary("""
        <opc:StructuredType Name="TreeNode">
          <opc:Field Name="Value" TypeName="opc:Int32" />
          <opc:Field Name="NoOfChildren" TypeName="opc:Int32" />
          <opc:Field Name="Children" TypeName="tns:TreeNode" LengthField="NoOfChildren" />
        </opc:StructuredType>
        """))
        let (def, all, codec) = convert("TreeNode", in: dict)
        let root = try XCTUnwrap(def)
        // The nested field points at the real id; no synthetic duplicate.
        XCTAssertEqual(root.fields.last?.dataTypeId, "ns=2;i=1")
        XCTAssertEqual(all.count, 1)
        var writer = OPCUABinaryWriter()
        writer.writeInt32(7)
        writer.writeInt32(1)
        writer.writeInt32(8)
        writer.writeInt32(0)
        let decoded = try codec.decode(root, body: writer.data)
        XCTAssertEqual(decoded.description, "{Value: 7, Children: [{Value: 8, Children: []}]}")
    }

    func test_mutuallyReferencingTypes_terminate() throws {
        let dict = try XCTUnwrap(dictionary("""
        <opc:StructuredType Name="A">
          <opc:Field Name="NoOfB" TypeName="opc:Int32" /><opc:Field Name="B" TypeName="tns:B" LengthField="NoOfB" />
        </opc:StructuredType>
        <opc:StructuredType Name="B">
          <opc:Field Name="NoOfA" TypeName="opc:Int32" /><opc:Field Name="A" TypeName="tns:A" LengthField="NoOfA" />
        </opc:StructuredType>
        """))
        let (def, all, codec) = convert("A", in: dict)
        let root = try XCTUnwrap(def)
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all.first { $0.name == "B" }?.fields.first?.dataTypeId, "ns=2;i=1")
        XCTAssertEqual(try codec.decode(root, body: Data([0, 0, 0, 0])).description, "{B: []}")
    }

    func test_unionWithCustomSwitchFieldAndValues_roundTrips() throws {
        let dict = try XCTUnwrap(dictionary("""
        <opc:StructuredType Name="Setting">
          <opc:Field Name="Mode" TypeName="opc:UInt32" />
          <opc:Field Name="Speed" TypeName="opc:Double" SwitchField="Mode" SwitchValue="10" />
          <opc:Field Name="Label" TypeName="opc:String" SwitchField="Mode" SwitchValue="20" />
          <opc:Field Name="Count" TypeName="opc:Int32" SwitchField="Mode" SwitchValue="30" />
        </opc:StructuredType>
        """))
        let (def, _, codec) = convert("Setting", in: dict)
        let union = try XCTUnwrap(def)
        XCTAssertTrue(union.isUnion)
        XCTAssertEqual(union.fields.map(\.name), ["Speed", "Label", "Count"])
        var writer = OPCUABinaryWriter()
        writer.writeUInt32(30)
        writer.writeInt32(-4)
        let decoded = try codec.decode(union, body: writer.data)
        XCTAssertEqual(decoded.description, "{Count: -4}")
        XCTAssertEqual(try codec.encode(decoded, as: union), writer.data)
    }

    func test_optionalFields_useBitPositionsAfterReservedBits() throws {
        let dict = try XCTUnwrap(dictionary("""
        <opc:StructuredType Name="Opt">
          <opc:Field Name="Reserved1" TypeName="opc:Bit" Length="2" />
          <opc:Field Name="NoteSpecified" TypeName="opc:Bit" />
          <opc:Field Name="Reserved2" TypeName="opc:Bit" Length="5" />
          <opc:Field Name="Id" TypeName="opc:Int32" />
          <opc:Field Name="Note" TypeName="opc:String" SwitchField="NoteSpecified" />
        </opc:StructuredType>
        """))
        let (def, _, codec) = convert("Opt", in: dict)
        let opt = try XCTUnwrap(def)
        XCTAssertEqual(opt.kind, .structureWithOptionalFields)
        XCTAssertEqual(opt.fields.last?.optionalBit, 2)
        XCTAssertEqual(opt.optionalMaskBits, 8)
        var writer = OPCUABinaryWriter()
        writer.writeUInt8(0b100)
        writer.writeInt32(1)
        writer.writeString("x")
        let decoded = try codec.decode(opt, body: writer.data)
        XCTAssertEqual(decoded.description, "{Id: 1, Note: x}")
        XCTAssertEqual(try codec.encode(decoded, as: opt), writer.data)
    }

    func test_dataBitFields_areReportedUnsupported() throws {
        let dict = try XCTUnwrap(dictionary("""
        <opc:StructuredType Name="Packed">
          <opc:Field Name="Running" TypeName="opc:Bit" />
          <opc:Field Name="Value" TypeName="opc:Int32" />
        </opc:StructuredType>
        """))
        XCTAssertNil(convert("Packed", in: dict).0)
    }

    func test_enumWidthsAndOptionSets() throws {
        let dict = try XCTUnwrap(dictionary("""
        <opc:EnumeratedType Name="Small" LengthInBits="8"><opc:EnumeratedValue Name="On" Value="1" /></opc:EnumeratedType>
        <opc:EnumeratedType Name="Flags" LengthInBits="16" IsOptionSet="true">
          <opc:EnumeratedValue Name="First" Value="1" /><opc:EnumeratedValue Name="Third" Value="4" />
        </opc:EnumeratedType>
        <opc:StructuredType Name="Row">
          <opc:Field Name="A" TypeName="opc:Int32" />
          <opc:Field Name="Mode" TypeName="tns:Small" />
          <opc:Field Name="Bits" TypeName="tns:Flags" />
          <opc:Field Name="Kind" TypeName="ua:NodeClass" />
          <opc:Field Name="B" TypeName="opc:Int32" />
        </opc:StructuredType>
        """))
        let (def, all, codec) = convert("Row", in: dict)
        let row = try XCTUnwrap(def)
        let flags = try XCTUnwrap(all.first { $0.name == "Flags" })
        XCTAssertEqual(flags.optionSetBase, 5)
        XCTAssertEqual(flags.enumFields.map(\.value), [0, 2])
        XCTAssertEqual(row.fields[3].dataTypeId, "i=257")
        var writer = OPCUABinaryWriter()
        writer.writeInt32(1)
        writer.writeUInt8(1)
        writer.writeUInt16(5)
        writer.writeInt32(2)
        writer.writeInt32(9)
        let decoded = try codec.decode(row, body: writer.data)
        XCTAssertEqual(decoded.description, "{A: 1, Mode: On (1), Bits: 5, Kind: 2, B: 9}")
        XCTAssertEqual(try codec.encode(decoded, as: row), writer.data)
    }

    func test_typesFromImportedDictionary_resolve() throws {
        let di = try XCTUnwrap(dictionary("""
        <opc:EnumeratedType Name="DeviceHealth" LengthInBits="32"><opc:EnumeratedValue Name="Normal" Value="0" /></opc:EnumeratedType>
        """, target: "http://opcfoundation.org/UA/DI/"))
        let dict = try XCTUnwrap(dictionary("""
        <opc:StructuredType Name="Status">
          <opc:Field Name="Health" TypeName="di:DeviceHealth" />
        </opc:StructuredType>
        """, extra: "xmlns:di=\"http://opcfoundation.org/UA/DI/\""))
        XCTAssertEqual(dict.foreignNamespaces, ["http://opcfoundation.org/UA/DI/"])
        let (def, _, codec) = convert("Status", in: dict, imports: ["http://opcfoundation.org/UA/DI/": di])
        let status = try XCTUnwrap(def)
        XCTAssertTrue(status.fields[0].dataTypeId.hasPrefix("dict:d-http://opcfoundation.org/UA/DI/#"))
        XCTAssertEqual(try codec.decode(status, body: Data([0, 0, 0, 0])).description, "{Health: Normal (0)}")
    }
}
