//
//  MonitorCardValueFormatTests.swift
//  OPC_playerTests
//
//  Floating point values on the Data Monitor cards use the same locale
//  format as Min/Max
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class MonitorCardValueFormatTests: XCTestCase {
    private let german = Locale(identifier: "de_DE")
    private let english = Locale(identifier: "en_US")

    func test_double_usesTheLocaleAndFourDecimals() {
        XCTAssertEqual(EnhancedDataCard.formattedFloatingPoint(.double(20.25327771712741), locale: german), "20,2533")
        XCTAssertEqual(EnhancedDataCard.formattedFloatingPoint(.double(20.25327771712741), locale: english), "20.2533")
        XCTAssertEqual(EnhancedDataCard.formattedFloatingPoint(.double(5), locale: german), "5")
        XCTAssertEqual(EnhancedDataCard.formattedFloatingPoint(.double(0), locale: german), "0")
    }

    func test_double_hasNoGroupingLikeIntegers() {
        // The same value reads the same for an Int and a Double item.
        XCTAssertEqual(MonitorNumberFormat.text(.double(1234.5), locale: german), "1234,5")
        XCTAssertEqual(MonitorNumberFormat.text(.double(1234.5), locale: english), "1234.5")
        XCTAssertEqual(MonitorNumberFormat.text(.double(1234), locale: german),
                       MonitorNumberFormat.text(.int32(1234), locale: german))
        XCTAssertEqual(MonitorNumberFormat.statistic(1234.5, integer: false, locale: german), "1234,5")
        XCTAssertEqual(MonitorNumberFormat.statistic(1234, integer: true, locale: german), "1234")
    }

    func test_float_dropsBinaryNoise() {
        XCTAssertEqual(EnhancedDataCard.formattedFloatingPoint(.float(20.1), locale: german), "20,1")
    }

    func test_extremeMagnitudes_useScientificNotation() throws {
        let tiny = try XCTUnwrap(EnhancedDataCard.formattedFloatingPoint(.double(0.000012), locale: english))
        XCTAssertTrue(tiny.uppercased().contains("E"), tiny)
        let huge = try XCTUnwrap(EnhancedDataCard.formattedFloatingPoint(.double(3e20), locale: english))
        XCTAssertTrue(huge.uppercased().contains("E"), huge)
    }

    func test_otherValues_keepTheirOwnRendering() {
        XCTAssertNil(EnhancedDataCard.formattedFloatingPoint(.int32(42)))
        XCTAssertNil(EnhancedDataCard.formattedFloatingPoint(.string("1.5")))
        XCTAssertNil(EnhancedDataCard.formattedFloatingPoint(.double(.nan)))
        XCTAssertNil(EnhancedDataCard.formattedFloatingPoint(.double(.infinity)))
    }

    func test_statistic_integerTypesHaveNoDecimalsOrGrouping() {
        XCTAssertEqual(MonitorNumberFormat.statistic(3028, integer: true, locale: english), "3028")
        XCTAssertEqual(MonitorNumberFormat.statistic(148, integer: true, locale: german), "148")
        // A fractional value of an integer item (never expected) keeps its decimals.
        XCTAssertEqual(MonitorNumberFormat.statistic(2.5, integer: true, locale: english), "2.5")
    }

    func test_statistic_floatsUseTheCardFormat() {
        XCTAssertEqual(MonitorNumberFormat.statistic(0.93884, integer: false, locale: german), "0,9388")
        XCTAssertEqual(MonitorNumberFormat.statistic(0.93884, integer: false, locale: english),
                       EnhancedDataCard.formattedFloatingPoint(.double(0.93884), locale: english))
    }

    func test_text_formatsFloatsAndKeepsOtherTypes() {
        XCTAssertEqual(MonitorNumberFormat.text(.double(19.29498742100645), locale: german), "19,295")
        XCTAssertEqual(MonitorNumberFormat.text(.int32(3028), locale: english), "3028")
        XCTAssertEqual(MonitorNumberFormat.text(.string("Sine"), locale: english), "Sine")
    }

    func test_text_rendersOtherValuesWithTheGivenDescription() {
        // The cross-server monitor decodes structures with each server's own types.
        let describe: (VariantValue) -> String = { _ in "decoded" }
        XCTAssertEqual(MonitorNumberFormat.text(.double(1234.5), locale: german, describe: describe), "1234,5")
        XCTAssertEqual(MonitorNumberFormat.text(.int32(7), locale: german, describe: describe), "decoded")
        XCTAssertEqual(MonitorNumberFormat.text(.double(.nan), locale: german, describe: describe), "decoded")
    }

    func test_statistics_onlyForNumbers() {
        XCTAssertTrue(MonitorNumberFormat.showsStatistics(for: .int32(1)))
        XCTAssertTrue(MonitorNumberFormat.showsStatistics(for: .double(1)))
        XCTAssertFalse(MonitorNumberFormat.showsStatistics(for: .boolean(true)))
        XCTAssertFalse(MonitorNumberFormat.showsStatistics(for: .string("x")))
        XCTAssertFalse(MonitorNumberFormat.showsStatistics(for: nil))
        XCTAssertTrue(MonitorNumberFormat.isInteger(.uint16(4)))
        XCTAssertFalse(MonitorNumberFormat.isInteger(.float(4)))
    }
}
