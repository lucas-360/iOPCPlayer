//
//  ValueInputParserTests.swift
//  OPC_playerTests
//
//  Strict parsing of typed user input (write, arrays, structure fields)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class ValueInputParserTests: XCTestCase {

    private func parse(_ text: String, _ type: UInt8) throws -> VariantValue {
        try OPCUAValueParser.parse(text, builtinType: type)
    }

    private func assertRejects(_ text: String, _ type: UInt8, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try parse(text, type), "\"\(text)\" for type \(type)", file: file, line: line)
    }

    // Integers

    func test_integerRanges() throws {
        XCTAssertEqual(try parse("65535", 5).description, "65535")
        assertRejects("65536", 5)
        assertRejects("-1", 5)
        XCTAssertEqual(try parse("255", 3).description, "255")
        assertRejects("256", 3)
        assertRejects("-1", 3)
        XCTAssertEqual(try parse("-128", 2).description, "-128")
        assertRejects("-129", 2)
        XCTAssertEqual(try parse("18446744073709551615", 9).description, "18446744073709551615")
        assertRejects("18446744073709551616", 9)
        XCTAssertEqual(try parse("-9223372036854775808", 8).description, "-9223372036854775808")
        assertRejects("", 6)
        assertRejects("12a", 6)
    }

    func test_int16OutOfRange_reportsRange() {
        XCTAssertThrowsError(try parse("40000", 4)) { error in
            guard case ValueInputError.outOfRange(_, _, let min, let max) = error else {
                return XCTFail("unexpected \(error)")
            }
            XCTAssertEqual(min, "-32768")
            XCTAssertEqual(max, "32767")
        }
    }

    func test_integerRadixPrefixesAndSeparators() throws {
        XCTAssertEqual(try parse("0xFF", 3).description, "255")
        XCTAssertEqual(try parse("16#00FF", 5).description, "255")
        XCTAssertEqual(try parse("0b1010", 6).description, "10")
        XCTAssertEqual(try parse("2#1010", 6).description, "10")
        XCTAssertEqual(try parse("0o17", 6).description, "15")
        XCTAssertEqual(try parse("1_000", 6).description, "1000")
        // Hex wider than the signed range is a bit pattern, as in PLC tools.
        XCTAssertEqual(try parse("0xFFFF", 4).description, "-1")
        XCTAssertEqual(try parse("-0x10", 4).description, "-16")
        assertRejects("0x1FFFF", 4)
        assertRejects("0xG1", 6)
    }

    // Decimals

    func test_decimalSeparatorsAndExponent() throws {
        XCTAssertEqual(try parse("12,5", 11).numericValue, 12.5)
        XCTAssertEqual(try parse("12.5", 11).numericValue, 12.5)
        XCTAssertEqual(try parse("1e-3", 11).numericValue ?? 0, 0.001, accuracy: 1e-12)
        XCTAssertEqual(try parse("-.5", 11).numericValue, -0.5)
        assertRejects("-", 11)
        assertRejects(".", 11)
        assertRejects("1.234,5", 11)
        assertRejects("1,2,3", 11)
        assertRejects("0x10", 11)
    }

    func test_floatOverflow_isRejected() {
        assertRejects("1e39", 10)
        assertRejects("1e400", 11)
    }

    // Other types

    func test_booleanAcceptsOnlyTrueFalseOneZero() throws {
        XCTAssertEqual(try parse("TRUE", 1).description, "true")
        XCTAssertEqual(try parse("0", 1).description, "false")
        assertRejects("yes", 1)
        assertRejects("", 1)
    }

    func test_dateTimeISO8601_withAndWithoutFraction() throws {
        guard case .dateTime(let whole) = try parse("2026-10-12T08:30:00Z", 13),
              case .dateTime(let fraction) = try parse("2026-10-12T08:30:00.250Z", 13) else {
            return XCTFail("not a date")
        }
        XCTAssertEqual(fraction.timeIntervalSince(whole), 0.25, accuracy: 0.001)
        guard case .dateTime(let max) = try parse("MaxDateTime", 13) else { return XCTFail("not a date") }
        XCTAssertEqual(max, OPCUADateTime.maxDate)
        assertRejects("yesterday", 13)
        assertRejects("", 13)
    }

    func test_byteStringAndExpandedNodeId() throws {
        XCTAssertEqual(try parse("0x0102FF", 15).description, "3 bytes")
        XCTAssertEqual(try parse("AQI=", 15).description, "2 bytes")
        assertRejects("0x123", 15)
        XCTAssertEqual(try parse("svr=1;nsu=urn:a;i=5", 18).description, "svr=1;nsu=urn:a;i=5")
        assertRejects("nsu=urn:a", 18)
        assertRejects("nsu=urn:a;i=5", 17)
    }

    // Arrays

    func test_arrayElementsAreCheckedWithIndex() {
        XCTAssertThrowsError(try OPCUAValueParser.parseArray("1;2;x", builtinType: 6)) { error in
            guard case ValueInputError.element(let index, _) = error else { return XCTFail("unexpected \(error)") }
            XCTAssertEqual(index, 2)
        }
        XCTAssertThrowsError(try OPCUAValueParser.parseArray("1,2,", builtinType: 6)) { error in
            guard case ValueInputError.emptyElement(2) = error else { return XCTFail("unexpected \(error)") }
        }
    }

    func test_arrayListSeparators() throws {
        XCTAssertEqual(try OPCUAValueParser.parseArray("", builtinType: 6).count, 0)
        XCTAssertEqual(try OPCUAValueParser.parseArray("1, 2, 3", builtinType: 6).map(\.description), ["1", "2", "3"])
        // With ";" or new lines the comma is a decimal separator.
        XCTAssertEqual(try OPCUAValueParser.parseArray("1,5; 2,5", builtinType: 11).compactMap(\.numericValue), [1.5, 2.5])
        XCTAssertEqual(try OPCUAValueParser.parseArray("1.5\n-2", builtinType: 11).compactMap(\.numericValue), [1.5, -2])
        XCTAssertEqual(try OPCUAValueParser.parseArray("true, 0", builtinType: 1).map(\.description), ["true", "false"])
        // NodeIds contain ";" themselves.
        XCTAssertEqual(try OPCUAValueParser.parseArray("ns=2;i=5, ns=2;s=A", builtinType: 17).map(\.description),
                       ["ns=2;i=5", "ns=2;s=A"])
        XCTAssertEqual(try OPCUAValueParser.parseArray("ns=2;s=A,B\ni=7", builtinType: 17).map(\.description),
                       ["ns=2;s=A,B", "i=7"])
    }

    // Variant building for writes

    func test_parseVariant_usesDeclaredType() throws {
        let uint16 = OPCUANodeId(numericId: 5)
        let variant = try OPCUADataTypeRegistry.parseVariant(from: "70", dataType: uint16)
        XCTAssertEqual(variant.builtinType, .uint16)
        XCTAssertThrowsError(try OPCUADataTypeRegistry.parseVariant(from: "70000", dataType: uint16))
        XCTAssertNotNil(OPCUADataTypeRegistry.validationMessage(for: "70000", dataType: uint16, isArray: false))
        XCTAssertNil(OPCUADataTypeRegistry.validationMessage(for: "7; 8", dataType: uint16, isArray: true))
        // Element type comes from the DataType, not from the first element.
        let array = try OPCUADataTypeRegistry.parseArrayVariant(from: "1;2", dataType: OPCUANodeId(numericId: 11))
        XCTAssertEqual(array.builtinType, .double)
        XCTAssertTrue(array.isArray)
    }

    func test_arrayInput_mustKeepTheCurrentElementCount() throws {
        let int32 = OPCUANodeId(numericId: 6)
        let current = VariantValue.array((0..<300).map { .int32(Int32($0)) })
        // "1;2;3" with its separators filtered out arrives as "123".
        let collapsed = try OPCUADataTypeRegistry.parseArrayVariant(from: "123", dataType: int32)
        XCTAssertThrowsError(try OPCUADataTypeRegistry.checkElementCount(of: collapsed, replacing: current)) { error in
            XCTAssertEqual(error as? ValueInputError, .elementCount(got: 1, expected: 300))
        }
        XCTAssertNotNil(OPCUADataTypeRegistry.validationMessage(for: "123", dataType: int32, isArray: true,
                                                                current: current))
        let full = (0..<300).map(String.init).joined(separator: ";")
        XCTAssertNil(OPCUADataTypeRegistry.validationMessage(for: full, dataType: int32, isArray: true,
                                                             current: current))
        // An empty or unknown current value takes any length.
        XCTAssertNoThrow(try OPCUADataTypeRegistry.checkElementCount(of: collapsed, replacing: .array([])))
        XCTAssertNoThrow(try OPCUADataTypeRegistry.checkElementCount(of: collapsed, replacing: nil))
        XCTAssertNoThrow(try OPCUADataTypeRegistry.checkElementCount(of: collapsed, replacing: .null))
    }

    func test_createVariant_defaultsEmptyInputButNeverZeroesInvalidInput() {
        // addRemoteNode starts new variables with "" -> the type's default.
        let empty = OPCUADataTypeRegistry.createVariant(from: "", dataType: OPCUANodeId(numericId: 6))
        XCTAssertEqual(empty.builtinType, .int32)
        XCTAssertEqual(empty.typedValue.description, "0")
        // Invalid text is sent as text so the server rejects it, never as 0.
        let invalid = OPCUADataTypeRegistry.createVariant(from: "40000", dataType: OPCUANodeId(numericId: 4))
        XCTAssertEqual(invalid.builtinType, .string)
    }

    func test_expandedNodeIdWithUri_isWrittenTypedToExpandedNodeIdVariables() throws {
        // The value goes out as ExpandedNodeId (nsu=/svr= kept by the bridge).
        let expandedType = OPCUANodeId(numericId: 18)
        let parsed = try OPCUADataTypeRegistry.parseVariant(from: "nsu=urn:a;i=5", dataType: expandedType)
        XCTAssertEqual(parsed.builtinType, .expandedNodeId)
        XCTAssertNil(OPCUADataTypeRegistry.validationMessage(for: "i=1\nsvr=1;i=5", dataType: expandedType, isArray: true))
        XCTAssertNil(OPCUADataTypeRegistry.validationMessage(for: "i=1\nns=2;i=5", dataType: expandedType, isArray: true))
        XCTAssertNoThrow(try OPCUADataTypeRegistry.parseVariant(from: "ns=2;i=5", dataType: expandedType))
        XCTAssertEqual(OPCUADataTypeRegistry.createVariant(from: "nsu=urn:a;i=5", dataType: expandedType).builtinType,
                       .expandedNodeId)
    }

    func test_expandedNodeIdWithUri_isRefusedForNodeIdVariables() {
        // A NodeId variable would get the id without its namespace URI.
        let nodeIdType = OPCUANodeId(numericId: 17)
        XCTAssertThrowsError(try OPCUADataTypeRegistry.parseVariant(from: "nsu=urn:a;i=5", dataType: nodeIdType))
    }
}
