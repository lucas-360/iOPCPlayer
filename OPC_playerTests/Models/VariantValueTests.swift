//
//  VariantValueTests.swift
//  OPC_playerTests
//
//  Tests for VariantValue enum and OPCUAVariant type
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
class VariantValueTests: XCTestCase {

    // VariantValue Description

    func test_null_description() {
        XCTAssertEqual(VariantValue.null.description, "(null)")
    }

    func test_boolean_description() {
        XCTAssertEqual(VariantValue.boolean(true).description, "true")
        XCTAssertEqual(VariantValue.boolean(false).description, "false")
    }

    func test_numericTypes_description() {
        XCTAssertEqual(VariantValue.sbyte(-42).description, "-42")
        XCTAssertEqual(VariantValue.byte(255).description, "255")
        XCTAssertEqual(VariantValue.int16(-1000).description, "-1000")
        XCTAssertEqual(VariantValue.uint16(65535).description, "65535")
        XCTAssertEqual(VariantValue.int32(-100000).description, "-100000")
        XCTAssertEqual(VariantValue.uint32(100000).description, "100000")
        XCTAssertEqual(VariantValue.int64(-9999999999).description, "-9999999999")
        XCTAssertEqual(VariantValue.uint64(9999999999).description, "9999999999")
    }

    func test_float_description() {
        let floatVal = VariantValue.float(3.14)
        XCTAssertTrue(floatVal.description.hasPrefix("3.14"))
    }

    func test_double_description() {
        XCTAssertEqual(VariantValue.double(2.718).description, "2.718")
    }

    func test_string_description() {
        XCTAssertEqual(VariantValue.string("hello").description, "hello")
        XCTAssertEqual(VariantValue.string("").description, "")
    }

    func test_guid_description() {
        let guid = "550E8400-E29B-41D4-A716-446655440000"
        XCTAssertEqual(VariantValue.guid(guid).description, guid)
    }

    func test_byteString_description() {
        let data = Data([0x01, 0x02, 0x03])
        XCTAssertEqual(VariantValue.byteString(data).description, "3 bytes")
    }

    func test_statusCode_description() {
        XCTAssertEqual(VariantValue.statusCode(0x80340000).description, "0x80340000")
        XCTAssertEqual(VariantValue.statusCode(0).description, "0x00000000")
    }

    func test_array_description() {
        let arr = VariantValue.array([.int32(1), .int32(2), .int32(3)])
        XCTAssertEqual(arr.description, "[1, 2, 3]")
    }

    func test_array_empty_description() {
        XCTAssertEqual(VariantValue.array([]).description, "[]")
    }

    // isNull

    func test_null_isNull_true() {
        XCTAssertTrue(VariantValue.null.isNull)
    }

    func test_nonNull_isNull_false() {
        XCTAssertFalse(VariantValue.boolean(false).isNull)
        XCTAssertFalse(VariantValue.int32(0).isNull)
        XCTAssertFalse(VariantValue.string("").isNull)
    }

    // OPCUAVariant Construction

    func test_variant_booleanInit() {
        let variant = OPCUAVariant(value: true, type: .boolean)
        XCTAssertEqual(variant.builtinType, .boolean)
        XCTAssertFalse(variant.isArray)
        if case .boolean(let val) = variant.typedValue {
            XCTAssertTrue(val)
        } else {
            XCTFail("Expected boolean typed value")
        }
    }

    func test_variant_int32Init() {
        let variant = OPCUAVariant(value: Int32(42), type: .int32)
        XCTAssertEqual(variant.builtinType, .int32)
        if case .int32(let val) = variant.typedValue {
            XCTAssertEqual(val, 42)
        } else {
            XCTFail("Expected int32 typed value")
        }
    }

    func test_variant_doubleInit() {
        let variant = OPCUAVariant(value: 3.14, type: .double)
        XCTAssertEqual(variant.builtinType, .double)
        if case .double(let val) = variant.typedValue {
            XCTAssertEqual(val, 3.14, accuracy: 0.001)
        } else {
            XCTFail("Expected double typed value")
        }
    }

    func test_variant_stringInit() {
        let variant = OPCUAVariant(value: "test", type: .string)
        XCTAssertEqual(variant.builtinType, .string)
        if case .string(let val) = variant.typedValue {
            XCTAssertEqual(val, "test")
        } else {
            XCTFail("Expected string typed value")
        }
    }

    func test_variant_description() {
        let variant = OPCUAVariant(value: 42, type: .int32)
        XCTAssertFalse(variant.description.isEmpty)
    }

    // DateTime text and lossless bridge values

    func test_dateTime_description_hasSecondsAndMilliseconds() {
        let date = Date(timeIntervalSince1970: 1_760_000_000.123)
        let text = VariantValue.dateTime(date).description
        XCTAssertEqual(text, date.formatted(OPCDateFormat.display))
        XCTAssertTrue(text.contains("123"), text)
        let seconds = Calendar.current.component(.second, from: date)
        XCTAssertTrue(text.contains(String(format: "%02d", seconds)), text)
    }

    @MainActor
    func test_persistDescription_usesISO8601ForDateTimes() {
        let date = Date(timeIntervalSince1970: 1_760_000_000.25)
        XCTAssertEqual(VariantValue.dateTime(date).persistDescription(), "2025-10-09T08:53:20.250Z")
        XCTAssertEqual(VariantValue.array([.dateTime(date), .dateTime(date)]).persistDescription(),
                       "[2025-10-09T08:53:20.250Z, 2025-10-09T08:53:20.250Z]")
        // Everything else keeps its normal text (or the given renderer).
        XCTAssertEqual(VariantValue.int32(7).persistDescription(), "7")
        XCTAssertEqual(VariantValue.array([.int32(1), .int32(2)]).persistDescription(), "[1, 2]")
        XCTAssertEqual(VariantValue.string("x").persistDescription(describe: { _ in "custom" }), "custom")
    }

    @MainActor
    func test_toObjC_typedArrays_keepElementTypes() throws {
        let dates = OPCUAVariant(typedValue: .array([.dateTime(Date(timeIntervalSince1970: 0)), .dateTime(.now)]),
                                 type: .dateTime, isArray: true)
        let objcDates = try dates.toObjC()
        XCTAssertEqual(objcDates.builtinType, .dateTime)
        XCTAssertTrue(objcDates.isArray)
        XCTAssertTrue((objcDates.arrayValue() ?? []).allSatisfy { $0 is Date })

        let texts = OPCUAVariant(typedValue: .array([.localizedText("a"), .localizedText("b")]),
                                 type: .localizedText, isArray: true)
        let objcTexts = try texts.toObjC()
        XCTAssertEqual(objcTexts.builtinType, .localizedText)
        XCTAssertEqual(objcTexts.arrayValue()?.count, 2)

        let guid = try OPCUAVariant(typedValue: .guid("72962B91-FA75-4AE6-8D28-B404DC7DAF63"), type: .guid).toObjC()
        XCTAssertEqual(guid.builtinType, .guid, "A Guid is written as Guid, not as String")
    }

    @MainActor
    func test_toObjC_refusesLossyFallbacks() {
        XCTAssertThrowsError(try OPCUAVariant(typedValue: .opaque("?"), type: .string).toObjC())
        let mixed = OPCUAVariant(
            typedValue: .array([.extensionObject(ExtensionObjectValue(encodingId: "i=1", body: Data())), .int32(1)]),
            type: .extensionObject, isArray: true)
        XCTAssertThrowsError(try mixed.toObjC(), "A structure array is never shortened")
    }
}
