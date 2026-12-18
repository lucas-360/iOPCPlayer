//
//  StructuredValueCodecTests.swift
//  OPC_playerTests
//
//  Binary codec, structure definitions and binary dictionaries
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class StructuredValueCodecTests: XCTestCase {

    // Builtins

    func test_builtins_roundTrip() throws {
        let values: [(UInt8, VariantValue)] = [
            (1, .boolean(true)), (2, .sbyte(-5)), (3, .byte(200)), (4, .int16(-1234)),
            (5, .uint16(54321)), (6, .int32(-7)), (7, .uint32(4_000_000_000)),
            (8, .int64(-9_000_000_000)), (9, .uint64(18_000_000_000_000_000_000)),
            (10, .float(1.5)), (11, .double(-2.25)), (12, .string("Grüße")),
            (17, .nodeId("ns=7;s=\"Root\".\"Objects\"")), (17, .nodeId("i=85")),
            (17, .nodeId("ns=3;i=70000")), (19, .statusCode(0x8034_0000)),
            (20, .qualifiedName("7:Speed")), (21, .localizedText("Hallo")),
        ]
        for (type, value) in values {
            var writer = OPCUABinaryWriter()
            try writer.writeBuiltin(type, value)
            var reader = OPCUABinaryReader(writer.data)
            let decoded = try reader.readBuiltin(type)
            XCTAssertEqual(decoded.description, value.description, "type \(type)")
            XCTAssertTrue(reader.isAtEnd, "type \(type) left bytes")
        }
    }

    func test_nullString_decodesAsNull() throws {
        var writer = OPCUABinaryWriter()
        writer.writeString(nil)
        var reader = OPCUABinaryReader(writer.data)
        XCTAssertTrue(try reader.readBuiltin(12).isNull)
    }

    func test_guid_roundTrip() throws {
        let guid = "72962B91-FA75-4AE6-8D28-B404DC7DAF63"
        var writer = OPCUABinaryWriter()
        try writer.writeGuid(guid)
        // Data1 is little-endian on the wire.
        XCTAssertEqual(Array(writer.data.prefix(4)), [0x91, 0x2B, 0x96, 0x72])
        var reader = OPCUABinaryReader(writer.data)
        XCTAssertEqual(try reader.readGuid(), guid)
    }

    func test_dateTime_roundTrip() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000.5)
        var writer = OPCUABinaryWriter()
        writer.writeDateTime(date)
        var reader = OPCUABinaryReader(writer.data)
        XCTAssertEqual(try reader.readDateTime().timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 0.001)
    }

    func test_variantArray_roundTrip() throws {
        var writer = OPCUABinaryWriter()
        try writer.writeVariant(.array([.int32(1), .int32(2), .int32(3)]))
        var reader = OPCUABinaryReader(writer.data)
        XCTAssertEqual(try reader.readVariant().description, "[1, 2, 3]")
    }

    func test_truncatedInput_throws() {
        var reader = OPCUABinaryReader(Data([0x01, 0x02]))
        XCTAssertThrowsError(try reader.readDouble())
    }

    // Structures

    private func codec(_ defs: [CustomDataTypeDefinition]) -> StructureCodec {
        var layouts: [String: ResolvedDataType] = [:]
        for id in 1...25 { layouts["i=\(id)"] = .builtin(UInt8(id)) }
        var byId: [String: CustomDataTypeDefinition] = [:]
        for def in defs {
            byId[def.dataTypeId] = def
            layouts[def.dataTypeId] = def.isEnumeration ? .enumeration(def.dataTypeId) : .structure(def.dataTypeId)
        }
        return StructureCodec(definition: { byId[$0] }, layout: { layouts[$0] })
    }

    private func field(_ name: String, _ type: String, rank: Int32 = -1, optional: Bool = false) -> CustomDataTypeDefinition.Field {
        .init(name: name, dataTypeId: type, valueRank: rank, arrayDimensions: [], maxStringLength: 0,
              isOptional: optional, description: "")
    }

    private func def(_ id: String, _ kind: CustomDataTypeDefinition.Kind = .structure,
                     _ fields: [CustomDataTypeDefinition.Field]) -> CustomDataTypeDefinition {
        CustomDataTypeDefinition(dataTypeId: id, name: id, kind: kind, encodingId: id + "_bin",
                                 baseDataTypeId: "i=22", fields: fields, enumFields: [])
    }

    func test_sixDofStructure_decodesAllFields() throws {
        let sixDof = def("ns=7;s=6Dof", .structure,
                         ["X", "Y", "Z", "Rx", "Ry", "Rz"].map { field($0, "i=11") })
        var writer = OPCUABinaryWriter()
        for v in [1.0, -2.5, 3.25, 0.0, 90.0, -45.5] { writer.writeDouble(v) }
        let value = try codec([sixDof]).decode(sixDof, body: writer.data)
        XCTAssertEqual(value.fields.map(\.name), ["X", "Y", "Z", "Rx", "Ry", "Rz"])
        XCTAssertEqual(value[field: "Y"]?.numericValue, -2.5)
        XCTAssertEqual(value[field: "Rz"]?.numericValue, -45.5)
    }

    func test_arrayOfSixInt32_decodes() throws {
        let type = def("ns=7;s=IntArray", .structure, [field("Values", "i=6", rank: 1)])
        var writer = OPCUABinaryWriter()
        writer.writeInt32(6)
        for v: Int32 in [1, 2, 3, 4, 5, 6] { writer.writeInt32(v) }
        let value = try codec([type]).decode(type, body: writer.data)
        XCTAssertEqual(value[field: "Values"]?.description, "[1, 2, 3, 4, 5, 6]")
    }

    func test_structure_encodeDecodeRoundTrip_withNestedAndOptional() throws {
        let inner = def("ns=2;i=1", .structure, [field("A", "i=6"), field("B", "i=12")])
        let outer = def("ns=2;i=2", .structureWithOptionalFields,
                        [field("Inner", "ns=2;i=1"), field("Note", "i=12", optional: true),
                         field("Count", "i=7", optional: true), field("Flags", "i=1", rank: 1)])
        let c = codec([inner, outer])
        let value = StructureValue(dataTypeId: "ns=2;i=2", typeName: "Outer", fields: [
            .init(name: "Inner", value: .structure(StructureValue(dataTypeId: "ns=2;i=1", typeName: "Inner",
                                                                   fields: [.init(name: "A", value: .int32(7)),
                                                                            .init(name: "B", value: .string("x"))]))),
            .init(name: "Note", value: .null),
            .init(name: "Count", value: .uint32(3)),
            .init(name: "Flags", value: .array([.boolean(true), .boolean(false)])),
        ])
        let body = try c.encode(value, as: outer)
        // Mask: only the second optional field (Count) is present.
        XCTAssertEqual(Array(body.prefix(4)), [0x02, 0, 0, 0])
        let decoded = try c.decode(outer, body: body)
        XCTAssertEqual(decoded.fields.map(\.name), ["Inner", "Count", "Flags"])
        XCTAssertEqual(decoded.description, "{Inner: {A: 7, B: x}, Count: 3, Flags: [true, false]}")
    }

    func test_optionalFieldsSharingABit_areWrittenTogether() throws {
        // 1.03 dictionary: Lo and Hi share switch bit 0, Tail has bit 1.
        var lo = field("Lo", "i=6", optional: true)
        lo.optionalBit = 0
        var hi = field("Hi", "i=6", optional: true)
        hi.optionalBit = 0
        var tail = field("Tail", "i=6", optional: true)
        tail.optionalBit = 1
        let type = def("ns=2;i=3", .structureWithOptionalFields, [lo, hi, tail])
        let c = codec([type])
        let value = StructureValue(dataTypeId: "ns=2;i=3", typeName: "Shared", fields: [
            .init(name: "Lo", value: .int32(5)),
            .init(name: "Hi", value: .null),
            .init(name: "Tail", value: .int32(9)),
        ])
        let body = try c.encode(value, as: type)
        // Mask + Lo + Hi (default 0, because its bit is set) + Tail.
        XCTAssertEqual(body.count, 4 + 3 * 4)
        let decoded = try c.decode(type, body: body)
        XCTAssertEqual(decoded.description, "{Lo: 5, Hi: 0, Tail: 9}")
    }

    func test_union_encodesSelectorAndValue() throws {
        let union = def("ns=2;i=3", .union, [field("AsInt", "i=6"), field("AsText", "i=12")])
        let c = codec([union])
        let value = StructureValue(dataTypeId: "ns=2;i=3", typeName: "U", fields: [.init(name: "AsText", value: .string("hi"))])
        let body = try c.encode(value, as: union)
        XCTAssertEqual(Array(body.prefix(4)), [0x02, 0, 0, 0])
        XCTAssertEqual(try c.decode(union, body: body).description, "{AsText: hi}")
    }

    func test_enumField_decodesName() throws {
        let colors = CustomDataTypeDefinition(
            dataTypeId: "ns=2;i=10", name: "Color", kind: .enumeration, encodingId: nil, baseDataTypeId: "i=29",
            fields: [], enumFields: [.init(value: 0, name: "Red", displayName: "Red", description: ""),
                                     .init(value: 1, name: "Green", displayName: "Green", description: "")])
        let type = def("ns=2;i=11", .structure, [field("Color", "ns=2;i=10")])
        var writer = OPCUABinaryWriter()
        writer.writeInt32(1)
        let value = try codec([colors, type]).decode(type, body: writer.data)
        XCTAssertEqual(value[field: "Color"]?.description, "Green (1)")
    }

    func test_hugeArrayCount_throwsInsteadOfAllocating() {
        let type = def("ns=2;i=20", .structure, [field("Values", "i=11", rank: 1)])
        var writer = OPCUABinaryWriter()
        writer.writeInt32(Int32.max)
        writer.writeDouble(1)
        XCTAssertThrowsError(try codec([type]).decode(type, body: writer.data))
        var reader = OPCUABinaryReader(Data([0x86, 0xFF, 0xFF, 0xFF, 0x7F]))
        XCTAssertThrowsError(try reader.readVariant())
    }

    func test_selfReferencingStructure_throwsInsteadOfRecursingForever() {
        let loop = def("ns=2;i=21", .structure, [field("Next", "ns=2;i=21")])
        XCTAssertThrowsError(try codec([loop]).decode(loop, body: Data()))
    }

    func test_matrixDimensionOverflow_throws() {
        let type = def("ns=2;i=22", .structure, [field("M", "i=3", rank: 4)])
        var writer = OPCUABinaryWriter()
        writer.writeInt32(4)
        for _ in 0..<4 { writer.writeInt32(Int32.max) }
        XCTAssertThrowsError(try codec([type]).decode(type, body: writer.data))
    }

    func test_unknownFieldType_throwsUnresolved() {
        let type = def("ns=2;i=12", .structure, [field("X", "ns=9;i=99")])
        XCTAssertThrowsError(try codec([type]).decode(type, body: Data([0, 0, 0, 0]))) { error in
            guard case OPCUABinaryError.unresolvedType("ns=9;i=99") = error else {
                return XCTFail("unexpected \(error)")
            }
        }
    }

    // Registry

    func test_registry_decodesSeededRange() {
        var writer = OPCUABinaryWriter()
        writer.writeDouble(0)
        writer.writeDouble(100)
        // A registry of its own: `shared` follows whichever pool is active.
        let decoded = CustomTypeRegistry().decode(ExtensionObjectValue(encodingId: "i=886", body: writer.data))
        XCTAssertEqual(decoded?.typeName, "Range")
        XCTAssertEqual(decoded?[field: "High"]?.numericValue, 100)
    }

    func test_registry_encodeSeededStructure_roundTrips() throws {
        let registry = CustomTypeRegistry()
        let frame = registry.defaultValue(for: "i=18814")
        guard case .structure(let s) = frame else { return XCTFail("no default 3DFrame") }
        let eo = try registry.encodeThrowing(s)
        XCTAssertEqual(eo.encodingId, "i=18823")
        XCTAssertEqual(eo.body.count, 48)
        XCTAssertEqual(registry.decode(eo)?.fields.count, 2)
    }

    func test_parseStructureDefinition() throws {
        var w = OPCUABinaryWriter()
        try w.writeNodeId("ns=7;i=5001")          // DefaultEncodingId
        try w.writeNodeId("i=22")                 // BaseDataType
        w.writeInt32(0)                           // Structure
        w.writeInt32(2)                           // field count
        for (name, type) in [("X", "i=11"), ("Values", "i=6")] {
            w.writeString(name)
            w.writeLocalizedText("")
            try w.writeNodeId(type)
            w.writeInt32(name == "Values" ? 1 : -1)
            w.writeInt32(-1)                      // ArrayDimensions null
            w.writeUInt32(0)
            w.writeUInt8(0)
        }
        let def = CustomTypeRegistry.parseDefinition(ExtensionObjectValue(encodingId: "i=122", body: w.data),
                                                     dataTypeId: "ns=7;i=5000", name: "Pose")
        XCTAssertEqual(def?.encodingId, "ns=7;i=5001")
        XCTAssertEqual(def?.fields.map(\.name), ["X", "Values"])
        XCTAssertEqual(def?.fields.last?.valueRank, 1)
    }

    func test_parseStructureDefinition_refusesAnImpossibleValueRank() throws {
        func definition(valueRank: Int32) throws -> CustomDataTypeDefinition? {
            var w = OPCUABinaryWriter()
            try w.writeNodeId("ns=7;i=5001")
            try w.writeNodeId("i=22")
            w.writeInt32(0)
            w.writeInt32(1)
            w.writeString("M")
            w.writeLocalizedText("")
            try w.writeNodeId("i=11")
            w.writeInt32(valueRank)
            w.writeInt32(-1)
            w.writeUInt32(0)
            w.writeUInt8(0)
            return CustomTypeRegistry.parseDefinition(ExtensionObjectValue(encodingId: "i=122", body: w.data),
                                                      dataTypeId: "ns=7;i=5000", name: "Matrix")
        }
        XCTAssertEqual(try definition(valueRank: 3)?.fields.first?.valueRank, 3)
        XCTAssertNil(try definition(valueRank: Int32.max), "A server-sent rank must not size an allocation")
        XCTAssertNil(try definition(valueRank: -4))
    }

    func test_parseEnumDefinition() throws {
        var w = OPCUABinaryWriter()
        w.writeInt32(2)
        for (value, name) in [(Int64(0), "Off"), (Int64(5), "On")] {
            w.writeInt64(value)
            w.writeLocalizedText(name)
            w.writeLocalizedText("")
            w.writeString(name)
        }
        let def = CustomTypeRegistry.parseDefinition(ExtensionObjectValue(encodingId: "i=123", body: w.data),
                                                     dataTypeId: "ns=7;i=6000", name: "Switch")
        XCTAssertTrue(def?.isEnumeration ?? false)
        XCTAssertEqual(def?.enumName(for: 5), "On")
    }

    // Binary dictionary (UA 1.03)

    func test_binaryDictionary_parsesStructuresArraysAndEnums() {
        let xml = """
        <opc:TypeDictionary xmlns:opc="http://opcfoundation.org/BinarySchema/" xmlns:tns="urn:test" TargetNamespace="urn:test">
          <opc:StructuredType Name="Pose" BaseType="ua:ExtensionObject">
            <opc:Field Name="NoOfAxes" TypeName="opc:Int32" />
            <opc:Field Name="Axes" TypeName="opc:Double" LengthField="NoOfAxes" />
            <opc:Field Name="Mode" TypeName="tns:Mode" />
          </opc:StructuredType>
          <opc:EnumeratedType Name="Mode" LengthInBits="32">
            <opc:EnumeratedValue Name="Auto" Value="0" />
            <opc:EnumeratedValue Name="Manual" Value="1" />
          </opc:EnumeratedType>
        </opc:TypeDictionary>
        """
        let dictionary = BinaryDictionary.parse(Data(xml.utf8))
        XCTAssertEqual(dictionary?.structured["Pose"]?.map(\.name), ["NoOfAxes", "Axes", "Mode"])
        XCTAssertEqual(dictionary?.structured["Pose"]?[1].lengthField, "NoOfAxes")
        XCTAssertEqual(dictionary?.enumerated["Mode"]?.last?.name, "Manual")
        XCTAssertEqual(BinaryDictionary.builtinId(for: "opc:Double"), 11)
        XCTAssertEqual(BinaryDictionary.builtinId(for: "ua:LocalizedText"), 21)
    }

    // Event field keys

    func test_eventFieldLabels() {
        XCTAssertEqual(EventFieldKey.label("ActiveState/Id"), "ActiveState › Id")
        XCTAssertEqual(EventFieldKey.label("7:Speed"), "Speed")
        XCTAssertLessThan(EventFieldKey.sortIndex("EventId"), EventFieldKey.sortIndex("7:Speed"))
    }

    // Typed variants

    func test_typedVariant_forStructureArgument_isEncodedExtensionObject() throws {
        let value = CustomTypeRegistry().defaultValue(for: "i=884")
        let variant = try OPCUAVariant.typed(value, dataTypeId: "i=884", valueRank: -1)
        XCTAssertEqual(variant.builtinType, .extensionObject)
        guard case .extensionObject(let eo) = variant.typedValue else { return XCTFail("not encoded") }
        XCTAssertEqual(eo.encodingId, "i=886")
        XCTAssertEqual(eo.body.count, 16)
    }

    func test_typedVariant_forSimpleSubtype_usesBuiltinBase() throws {
        let variant = try OPCUAVariant.typed(.double(1.5), dataTypeId: "i=290", valueRank: -1)
        XCTAssertEqual(variant.builtinType, .double)
    }

    func test_containsUndecoded_findsRawStructuresInArrays() {
        let raw = VariantValue.extensionObject(ExtensionObjectValue(encodingId: "ns=2;i=5001", body: Data([1, 2])))
        XCTAssertTrue(raw.containsUndecoded)
        XCTAssertTrue(VariantValue.array([.int32(1), raw]).containsUndecoded)
        XCTAssertFalse(VariantValue.array([.int32(1), .double(2)]).containsUndecoded)
    }

    func test_containsUndecodedParts_findsRawFieldsInsideStructures() {
        let raw = VariantValue.extensionObject(ExtensionObjectValue(encodingId: "ns=2;i=5001", body: Data([1])))
        let nested = VariantValue.structure(StructureValue(dataTypeId: "ns=2;i=1", typeName: "T",
                                                           fields: [.init(name: "Inner", value: raw)]))
        XCTAssertFalse(nested.containsUndecoded)
        XCTAssertTrue(nested.containsUndecodedParts)
        XCTAssertTrue(VariantValue.array([nested]).containsUndecodedParts)
    }

    // DateTime limits (Part 6 5.2.2.5)

    private func roundTripTicks(_ ticks: Int64) throws -> Int64 {
        var writer = OPCUABinaryWriter()
        writer.writeInt64(ticks)
        var reader = OPCUABinaryReader(writer.data)
        let date = try reader.readDateTime()
        var out = OPCUABinaryWriter()
        out.writeDateTime(date)
        var back = OPCUABinaryReader(out.data)
        return try back.readInt64()
    }

    func test_dateTimeLimits_roundTripWithoutTrapping() throws {
        XCTAssertEqual(try roundTripTicks(.max), .max)
        XCTAssertEqual(try roundTripTicks(2_650_467_743_999_999_999), .max)
        XCTAssertEqual(try roundTripTicks(0), 0)
        XCTAssertEqual(try roundTripTicks(-1), 0)
        XCTAssertEqual(try roundTripTicks(.min), 0)
        XCTAssertEqual(try roundTripTicks(.min + 116_444_736_000_000_000 - 1), 0)
        let normal: Int64 = 133_000_000_000_000_000
        XCTAssertEqual(try roundTripTicks(normal), normal)
    }

    func test_writeDateTime_clampsOutOfRangeDates() throws {
        // distantFuture (year 4001) is still a regular DateTime.
        XCTAssertEqual(try roundTripTicks(OPCUADateTime.ticks(for: .distantFuture)),
                       OPCUADateTime.ticks(for: .distantFuture))
        for (date, expected) in [(Date(timeIntervalSince1970: 1e15), Int64.max), (Date.distantPast, 0),
                                 (Date(timeIntervalSince1970: -12_000_000_000), 0),
                                 (Date(timeIntervalSince1970: .nan), 0)] {
            var writer = OPCUABinaryWriter()
            writer.writeDateTime(date)
            var reader = OPCUABinaryReader(writer.data)
            XCTAssertEqual(try reader.readInt64(), expected, "\(date)")
        }
    }

    func test_structureWithMaxDateTimeField_encodes() throws {
        let type = def("ns=2;i=30", .structure, [field("ValidUntil", "i=13"), field("Count", "i=6")])
        var writer = OPCUABinaryWriter()
        writer.writeInt64(.max)
        writer.writeInt32(5)
        let c = codec([type])
        let decoded = try c.decode(type, body: writer.data)
        XCTAssertEqual(try c.encode(decoded, as: type), writer.data)
    }

    func test_coercedInteger_rejectsNonFiniteAndClampsHuge() throws {
        XCTAssertThrowsError(try VariantValue.double(.nan).coercedInteger())
        XCTAssertThrowsError(try VariantValue.double(.infinity).coercedInteger())
        XCTAssertEqual(try VariantValue.double(1e30).coercedInteger(), .max)
        XCTAssertEqual(try VariantValue.double(-1e30).coercedInteger(), .min)
        XCTAssertEqual(try VariantValue.double(1e30).coercedUnsigned(), .max)
    }

    func test_coercedUnsigned_keepsLargeIntegersExact() throws {
        XCTAssertEqual(try VariantValue.int64(9_007_199_254_740_993).coercedUnsigned(), 9_007_199_254_740_993)
        XCTAssertEqual(try VariantValue.int64(.max).coercedUnsigned(), UInt64(Int64.max))
        XCTAssertEqual(try VariantValue.int64(-5).coercedUnsigned(), 0)
        XCTAssertEqual(try VariantValue.uint32(.max).coercedUnsigned(), UInt64(UInt32.max))
        XCTAssertEqual(try VariantValue.double(2.6).coercedUnsigned(), 3)
        XCTAssertEqual(try VariantValue.float(-1).coercedUnsigned(), 0)
    }

    // Strict decoding

    func test_trailingBytes_throw() throws {
        let type = def("ns=2;i=31", .structure, [field("A", "i=6")])
        XCTAssertThrowsError(try codec([type]).decode(type, body: Data([1, 0, 0, 0, 9, 9, 9])))
        XCTAssertNoThrow(try codec([type]).decode(type, body: Data([1, 0, 0, 0])))
    }

    func test_unionWithUnknownSelector_throws() {
        let union = def("ns=2;i=32", .union, [field("A", "i=6")])
        XCTAssertThrowsError(try codec([union]).decode(union, body: Data([5, 0, 0, 0, 1, 0, 0, 0])))
        XCTAssertEqual(try codec([union]).decode(union, body: Data([0, 0, 0, 0])).fields.count, 0)
    }

    func test_registryDecode_remembersUnresolvableFieldType() {
        // No session: the field type can never be resolved, so the body is
        // reported and remembered instead of being decoded again per render.
        let registry = CustomTypeRegistry()
        registry.register(def("ns=2;i=40", .structure, [field("A", "i=6"), field("B", "ns=9;i=999")]))
        let eo = ExtensionObjectValue(encodingId: "ns=2;i=40_bin", body: Data([1, 0, 0, 0]))
        XCTAssertNil(registry.decode(eo))
        XCTAssertNotNil(registry.decodeFailure(for: "ns=2;i=40_bin"))
        XCTAssertEqual(registry.decodeCacheFootprint, 4)
    }

    func test_registryDecode_reportsFailureForTrailingBytes() {
        let registry = CustomTypeRegistry()
        var writer = OPCUABinaryWriter()
        writer.writeDouble(0)
        writer.writeDouble(1)
        writer.writeBytes([1, 2, 3])
        XCTAssertNil(registry.decode(ExtensionObjectValue(encodingId: "i=886", body: writer.data)))
        XCTAssertNotNil(registry.decodeFailure(for: "i=886"))
    }

    // Decode cache

    func test_decodeCache_isBoundedByBodyBytes() {
        let registry = CustomTypeRegistry()
        // Seeded OptionSet (i=12755): two ByteStrings, so any body size decodes.
        func body(_ size: Int, tag: UInt8) -> ExtensionObjectValue {
            var writer = OPCUABinaryWriter()
            writer.writeByteString(Data(repeating: tag, count: size))
            writer.writeByteString(Data([tag]))
            return ExtensionObjectValue(encodingId: "i=12765", body: writer.data)
        }
        for tag in 0..<20 {
            XCTAssertNotNil(registry.decode(body(300_000, tag: UInt8(tag))))
        }
        // Only the few most recent large bodies stay cached.
        XCTAssertLessThanOrEqual(registry.decodeCacheFootprint, 4 * 300_100)
        // Small bodies: bounded by entries and bytes.
        for i in 0..<3000 {
            var writer = OPCUABinaryWriter()
            writer.writeDouble(Double(i))
            writer.writeDouble(0)
            XCTAssertNotNil(registry.decode(ExtensionObjectValue(encodingId: "i=886", body: writer.data)))
        }
        XCTAssertLessThanOrEqual(registry.decodeCacheFootprint, 4 * 300_100 + 2048 * 16)
        // Cached result of a large body is still found.
        let again = body(300_000, tag: 19)
        XCTAssertEqual(registry.decode(again)?.fields.count, 2)
    }

    func test_namespacesChanged() {
        XCTAssertFalse(CustomTypeRegistry.namespacesChanged(from: ["http://opcfoundation.org/UA/", "urn:a"],
                                                            to: ["http://opcfoundation.org/UA/", "urn:a"]))
        XCTAssertTrue(CustomTypeRegistry.namespacesChanged(from: ["http://opcfoundation.org/UA/", "urn:a"],
                                                           to: ["http://opcfoundation.org/UA/", "urn:b", "urn:a"]))
        // Unknown before or after: cached ns=N ids can't be trusted.
        XCTAssertTrue(CustomTypeRegistry.namespacesChanged(from: [], to: ["urn:a"]))
        XCTAssertTrue(CustomTypeRegistry.namespacesChanged(from: ["urn:a"], to: nil))
    }

    // Variant fields holding structures

    func test_keyValuePairWithStructureValue_roundTrips() throws {
        let registry = CustomTypeRegistry()
        let range = StructureValue(dataTypeId: "i=884", typeName: "Range",
                                   fields: [.init(name: "Low", value: .double(1)), .init(name: "High", value: .double(2))])
        let pair = StructureValue(dataTypeId: "i=14533", typeName: "KeyValuePair",
                                  fields: [.init(name: "Key", value: .qualifiedName("k")),
                                           .init(name: "Value", value: .structure(range))])
        let eo = try registry.encodeThrowing(pair)
        let decoded = registry.decode(eo)
        XCTAssertEqual(decoded?.description, "{Key: k, Value: {Low: 1.0, High: 2.0}}")

        let list = StructureValue(dataTypeId: "i=14533", typeName: "KeyValuePair",
                                  fields: [.init(name: "Key", value: .qualifiedName("k")),
                                           .init(name: "Value", value: .array([.structure(range), .structure(range)]))])
        let listEO = try registry.encodeThrowing(list)
        XCTAssertEqual(registry.decode(listEO)?[field: "Value"]?.description,
                       "[{Low: 1.0, High: 2.0}, {Low: 1.0, High: 2.0}]")
    }

    func test_writeBuiltinExtensionObject_neverWritesNullForAStructure() {
        var writer = OPCUABinaryWriter()
        let s = StructureValue(dataTypeId: "i=884", typeName: "Range", fields: [])
        XCTAssertThrowsError(try writer.writeBuiltin(22, .structure(s)))
        XCTAssertNoThrow(try writer.writeBuiltin(22, .null))
    }

    func test_undecodableInlineField_isWrittenUnchanged() throws {
        let inner = def("ns=2;i=60", .structure, [field("A", "i=6")])
        let outer = def("ns=2;i=61", .structure, [field("Inner", "ns=2;i=60"), field("B", "i=3")])
        let raw = ExtensionObjectValue(encodingId: "ns=2;i=60_bin", body: Data([9, 0, 0, 0]))
        let value = StructureValue(dataTypeId: "ns=2;i=61", typeName: "Outer",
                                   fields: [.init(name: "Inner", value: .extensionObject(raw)), .init(name: "B", value: .byte(1))])
        XCTAssertEqual(Array(try codec([inner, outer]).encode(value, as: outer)), [9, 0, 0, 0, 1])
        // A body of another type is never written in its place.
        var other = value
        other.fields[0].value = .extensionObject(ExtensionObjectValue(encodingId: "ns=2;i=99", body: Data([1])))
        XCTAssertThrowsError(try codec([inner, outer]).encode(other, as: outer))
    }

    // ExpandedNodeId

    func test_expandedNodeId_roundTripsWithFlags() throws {
        for text in ["i=5", "nsu=urn:a;i=5", "svr=2;nsu=urn:a;s=X", "svr=1;i=5"] {
            var writer = OPCUABinaryWriter()
            try writer.writeBuiltin(18, .nodeId(text))
            var reader = OPCUABinaryReader(writer.data)
            XCTAssertEqual(try reader.readBuiltin(18).description, text)
            XCTAssertTrue(reader.isAtEnd)
        }
        var writer = OPCUABinaryWriter()
        try writer.writeBuiltin(18, .nodeId("svr=1;nsu=u;i=5"))
        XCTAssertEqual(Array(writer.data), [0xC0, 5, 1, 0, 0, 0, 0x75, 1, 0, 0, 0])
    }

    func test_variantWithExpandedNodeIdText_isWrittenAsExpandedNodeId() throws {
        XCTAssertEqual(VariantValue.nodeId("ns=2;i=5").variantTypeCode, 17)
        XCTAssertEqual(VariantValue.nodeId("nsu=urn:a;i=5").variantTypeCode, 18)
        XCTAssertEqual(VariantValue.array([.nodeId("i=1"), .nodeId("svr=1;i=2")]).variantTypeCode, 18)
        var writer = OPCUABinaryWriter()
        try writer.writeVariant(.nodeId("nsu=urn:a;i=5"))
        var reader = OPCUABinaryReader(writer.data)
        XCTAssertEqual(try reader.readVariant().description, "nsu=urn:a;i=5")
        XCTAssertTrue(reader.isAtEnd)
    }

    func test_typedVariant_refusesExpandedNodeIdTheBridgeCantSend() {
        XCTAssertThrowsError(try OPCUAVariant.typed(.nodeId("nsu=urn:a;i=5"), dataTypeId: "i=24", valueRank: -1))
        XCTAssertThrowsError(try OPCUAVariant.typed(.array([.nodeId("svr=1;i=5")]), dataTypeId: "i=24", valueRank: 1))
        XCTAssertNoThrow(try OPCUAVariant.typed(.nodeId("ns=1;i=5"), dataTypeId: "i=24", valueRank: -1))
    }

    // Matrices

    func test_matrixField_keepsDimensions() throws {
        let type = def("ns=2;i=40", .structure, [field("Grid", "i=10", rank: 2)])
        var writer = OPCUABinaryWriter()
        writer.writeInt32(2)
        writer.writeInt32(3)
        writer.writeInt32(4)
        for i in 0..<12 { writer.writeFloat(Float(i)) }
        let c = codec([type])
        let decoded = try c.decode(type, body: writer.data)
        XCTAssertEqual(decoded.fieldValue(named: "Grid")?.arrayDimensions, [3, 4])
        XCTAssertEqual(try c.encode(decoded, as: type), writer.data)

        var wrong = decoded
        wrong.fields[0].value = .array([.float(1)])
        XCTAssertThrowsError(try c.encode(wrong, as: type))
    }

    func test_matrixDefault_usesDeclaredDimensions() throws {
        let gridField = CustomDataTypeDefinition.Field(
            name: "Grid", dataTypeId: "i=10", valueRank: 2, arrayDimensions: [2, 3], maxStringLength: 0,
            isOptional: false, description: "")
        XCTAssertEqual(try StructureCodec.matrixDimensions(for: gridField, carried: nil, count: 6), [2, 3])
        XCTAssertEqual(try StructureCodec.matrixDimensions(for: gridField, carried: nil, count: 0), [0, 0])
        XCTAssertThrowsError(try StructureCodec.matrixDimensions(for: gridField, carried: nil, count: 5))
    }

    // OptionSets

    func test_optionSetField_usesBaseWidth() throws {
        var flags = CustomDataTypeDefinition(
            dataTypeId: "ns=2;i=50", name: "Flags", kind: .enumeration, encodingId: nil, baseDataTypeId: "i=3",
            fields: [], enumFields: [.init(value: 0, name: "A", displayName: "A", description: "")])
        flags.optionSetBase = 3
        let type = def("ns=2;i=51", .structure, [field("Flags", "ns=2;i=50"), field("Count", "i=6")])
        var layouts: [String: ResolvedDataType] = [:]
        for id in 1...25 { layouts["i=\(id)"] = .builtin(UInt8(id)) }
        layouts["ns=2;i=50"] = .builtin(3)
        layouts["ns=2;i=51"] = .structure("ns=2;i=51")
        let byId = ["ns=2;i=50": flags, "ns=2;i=51": type]
        let c = StructureCodec(definition: { byId[$0] }, layout: { layouts[$0] })
        let body = Data([0x05, 7, 0, 0, 0])
        let decoded = try c.decode(type, body: body)
        XCTAssertEqual(decoded[field: "Flags"]?.description, "5")
        XCTAssertEqual(decoded[field: "Count"]?.description, "7")
        XCTAssertEqual(try c.encode(decoded, as: type), body)
    }

    func test_seededAccessLevel_isOptionSet() throws {
        let registry = CustomTypeRegistry()
        XCTAssertEqual(registry.optionSet(for: "i=15031")?.optionSetDescription(3), "CurrentRead | CurrentWrite (0x3)")
        XCTAssertEqual(registry.optionSet(for: "i=15031")?.optionSetDescription(0x81), "CurrentRead | Bit 7 (0x81)")
        let variant = try OPCUAVariant.typed(.byte(3), dataTypeId: "i=15031", valueRank: -1)
        XCTAssertEqual(variant.builtinType, .byte)
    }

    func test_editingDefinition_prefersConcreteSubtype() throws {
        let registry = CustomTypeRegistry()
        guard let declared = registry.definition(for: "i=884"),
              case .structure(let other) = registry.defaultValue(for: "i=887") else { return XCTFail("seeds missing") }
        XCTAssertEqual(registry.editingDefinition(declared: declared, value: .structure(other)).dataTypeId, "i=887")
        XCTAssertEqual(registry.editingDefinition(declared: declared, value: .null).dataTypeId, "i=884")
    }

    func test_monitoredItemIds_areUniqueAcrossSubscriptions() {
        let node = OPCUANodeId(namespaceIndex: 2, numericId: 100)
        let first = OPCUAMonitoredItem(id: 1, subscriptionId: 10, nodeId: node, displayName: "A")
        let second = OPCUAMonitoredItem(id: 1, subscriptionId: 11, nodeId: node, displayName: "A")
        XCTAssertEqual(first.monitoredItemId, second.monitoredItemId)
        XCTAssertNotEqual(first.id, second.id)
    }
}
