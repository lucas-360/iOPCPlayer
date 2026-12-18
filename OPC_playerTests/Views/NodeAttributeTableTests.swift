//
//  NodeAttributeTableTests.swift
//  OPC_playerTests
//
//  Attribute values of the node detail table: localized ValueRank and
//  access level texts with the raw number kept
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class NodeAttributeTableTests: XCTestCase {
    /// The texts a value may show: the English base text, or the German
    /// translation of the expected catalog key when the Mac runs in German.
    /// A misspelled key or a raw identifier matches neither.
    private func accepted(_ english: String, key: String, _ arguments: CVarArg...) -> Set<String> {
        var texts: Set<String> = [english]
        if let path = Bundle.main.path(forResource: "de", ofType: "lproj"),
           let german = Bundle(path: path) {
            let format = german.localizedString(forKey: key, value: key, table: "Localizable")
            texts.insert(arguments.isEmpty ? format : String(format: format, arguments: arguments))
        }
        return texts
    }

    private func assertValue(_ actual: String, is accepted: Set<String>,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(accepted.contains(actual), "\"\(actual)\" is none of \(accepted.sorted())",
                      file: file, line: line)
    }

    func test_valueRank_isLocalizedWithTheNumber() {
        assertValue(NodeAttributeTable.valueRankString(-1), is: accepted("Scalar (-1)", key: "Scalar (-1)"))
        assertValue(NodeAttributeTable.valueRankString(-2), is: accepted("Any (-2)", key: "Any (-2)"))
        assertValue(NodeAttributeTable.valueRankString(-3),
                    is: accepted("Scalar or One Dimension (-3)", key: "Scalar or One Dimension (-3)"))
        assertValue(NodeAttributeTable.valueRankString(0),
                    is: accepted("One or More Dimensions (0)", key: "One or More Dimensions (0)"))
        assertValue(NodeAttributeTable.valueRankString(1),
                    is: accepted("One Dimension (1)", key: "One Dimension (1)"))
        assertValue(NodeAttributeTable.valueRankString(3),
                    is: accepted("3 Dimensions", key: "%lld Dimensions", 3))
    }

    func test_valueRank_outOfSpec_showsTheRawNumber() {
        XCTAssertEqual(NodeAttributeTable.valueRankString(-7), "-7")
        XCTAssertEqual(NodeAttributeTable.valueRankString(.min), "\(Int32.min)")
    }

    func test_accessLevelNone_isLocalized() {
        assertValue(NodeAttributeTable.accessLevelString(0), is: accepted("None (0x00)", key: "None (%@)", "0x00"))
        XCTAssertEqual(NodeAttributeTable.accessLevelString(3), "CurrentRead | CurrentWrite (0x03)")
    }
}
