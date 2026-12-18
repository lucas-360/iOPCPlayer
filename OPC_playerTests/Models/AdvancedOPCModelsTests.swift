//
//  AdvancedOPCModelsTests.swift
//  OPC_playerTests
//
//  Tests for advanced OPC UA model types (structures, enums, events, etc.)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
class AdvancedOPCModelsTests: XCTestCase {

    // EditableStructuredDataType

    func test_structuredDataType_defaultInit() {
        let sdt = EditableStructuredDataType()
        XCTAssertEqual(sdt.name, "NewStructure")
        XCTAssertEqual(sdt.baseType, "Structure")
        XCTAssertFalse(sdt.isAbstract)
        XCTAssertFalse(sdt.isUnion)
        XCTAssertTrue(sdt.fields.isEmpty)
    }

    func test_structuredDataType_customInit() {
        let sdt = EditableStructuredDataType(
            name: "SensorData",
            nodeId: "ns=2;i=100",
            description: "Sensor readings",
            isAbstract: false,
            baseType: "Structure",
            isUnion: false
        )
        XCTAssertEqual(sdt.name, "SensorData")
        XCTAssertEqual(sdt.nodeId, "ns=2;i=100")
        XCTAssertEqual(sdt.description, "Sensor readings")
    }

    func test_structuredDataType_addField() {
        let sdt = EditableStructuredDataType(name: "TestStruct")
        let field = EditableStructureField(name: "Temperature", dataType: "Double")
        sdt.addField(field)
        XCTAssertEqual(sdt.fields.count, 1)
        XCTAssertEqual(sdt.fields.first?.name, "Temperature")
    }

    func test_structuredDataType_removeField() {
        let sdt = EditableStructuredDataType(name: "TestStruct")
        let field1 = EditableStructureField(name: "Field1", dataType: "Int32")
        let field2 = EditableStructureField(name: "Field2", dataType: "String")
        sdt.addField(field1)
        sdt.addField(field2)
        XCTAssertEqual(sdt.fields.count, 2)

        sdt.removeField(field1)
        XCTAssertEqual(sdt.fields.count, 1)
        XCTAssertEqual(sdt.fields.first?.name, "Field2")
    }

    func test_structuredDataType_duplicate() {
        let original = EditableStructuredDataType(
            name: "Original",
            description: "Test",
            isAbstract: true,
            baseType: "Structure",
            isUnion: false
        )
        original.addField(EditableStructureField(name: "F1", dataType: "Int32"))

        let copy = original.duplicate()
        XCTAssertEqual(copy.name, "Original_Copy")
        XCTAssertEqual(copy.description, "Test")
        XCTAssertTrue(copy.isAbstract)
        XCTAssertEqual(copy.fields.count, 1)
        XCTAssertNotEqual(copy.id, original.id)
    }

    func test_structuredDataType_duplicate_keepsItsNamespace() {
        let original = EditableStructuredDataType(name: "Point", nodeId: "ns=3;i=100")
        XCTAssertTrue(original.duplicate().nodeId.hasPrefix("ns=3;s=Point_Copy-"))
        XCTAssertTrue(original.duplicate(namespaceIndex: 2).nodeId.hasPrefix("ns=2;s="))
        XCTAssertTrue(EditableStructuredDataType(name: "Free").duplicate().nodeId.hasPrefix("ns=1;s="))
    }

    // EditableStructureField

    func test_structureField_defaultInit() {
        let field = EditableStructureField()
        XCTAssertEqual(field.name, "Field1")
        XCTAssertEqual(field.dataType, "String")
        XCTAssertEqual(field.valueRank, -1)
        XCTAssertFalse(field.isOptional)
    }

    func test_structureField_customInit() {
        let field = EditableStructureField(
            name: "Pressure",
            dataType: "Double",
            valueRank: 0,
            isOptional: true
        )
        XCTAssertEqual(field.name, "Pressure")
        XCTAssertEqual(field.dataType, "Double")
        XCTAssertEqual(field.valueRank, 0)
        XCTAssertTrue(field.isOptional)
    }

    func test_structureField_duplicate() {
        let original = EditableStructureField(name: "Speed", dataType: "Float")
        let copy = original.duplicate()
        XCTAssertEqual(copy.name, "Speed")
        XCTAssertEqual(copy.dataType, "Float")
        XCTAssertNotEqual(copy.id, original.id)
    }

    // Identifiable conformance

    func test_structuredDataType_identifiable() {
        let sdt1 = EditableStructuredDataType(name: "A")
        let sdt2 = EditableStructuredDataType(name: "B")
        XCTAssertNotEqual(sdt1.id, sdt2.id)
    }

    func test_structureField_identifiable() {
        let f1 = EditableStructureField(name: "F1")
        let f2 = EditableStructureField(name: "F2")
        XCTAssertNotEqual(f1.id, f2.id)
    }

    // OptionSet / Enumeration values

    func test_optionSet_nextValue_isLowestFreeBit_andNilWhenFull() {
        let options = EditableEnumeration(name: "Opts", isOptionSet: true)
        options.optionSetBaseType = .byte
        XCTAssertEqual(options.generateNextValue(), 0)
        for bit in [0, 1, 3] { options.addValue(EditableEnumValue(name: "B\(bit)", value: Int64(bit))) }
        XCTAssertEqual(options.generateNextValue(), 2, "Gaps are filled first")
        for bit in [2, 4, 5, 6, 7] { options.addValue(EditableEnumValue(name: "B\(bit)", value: Int64(bit))) }
        XCTAssertNil(options.generateNextValue(), "All 8 bits of a Byte are used")
    }

    func test_enumeration_nextValue_neverTraps() {
        let enumeration = EditableEnumeration(name: "E")
        enumeration.addValue(EditableEnumValue(name: "Huge", value: Int64.max))
        XCTAssertNil(enumeration.generateNextValue())
        let small = EditableEnumeration(name: "S")
        small.addValue(EditableEnumValue(name: "A", value: 4))
        XCTAssertEqual(small.generateNextValue(), 5)
    }

    func test_switchingToOptionSet_convertsMasksToBits() {
        let enumeration = EditableEnumeration(name: "Legacy")
        for mask in [1, 2, 4, 8] as [Int64] { enumeration.addValue(EditableEnumValue(name: "M\(mask)", value: mask)) }
        enumeration.isOptionSet = true
        XCTAssertEqual(enumeration.values.map(\.value), [0, 1, 2, 3])
        XCTAssertEqual(enumeration.baseType, "UInt32")
    }
}
