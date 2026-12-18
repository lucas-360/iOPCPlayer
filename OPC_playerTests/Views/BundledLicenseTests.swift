//
//  BundledLicenseTests.swift
//  OPC_playerTests
//
//  The full Apache 2.0 and MPL 2.0 texts shown in About ▸ Licenses ship
//  in the app bundle
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class BundledLicenseTests: XCTestCase {
    func test_fullTexts_areInTheBundle() throws {
        let apache = try XCTUnwrap(BundledLicense.apache2.text)
        XCTAssertTrue(apache.contains("Apache License"))
        XCTAssertTrue(apache.contains("END OF TERMS AND CONDITIONS"))
        XCTAssertFalse(apache.contains("GNU GENERAL PUBLIC LICENSE"), "only the license the app uses")

        let mpl = try XCTUnwrap(BundledLicense.mpl2.text)
        XCTAssertTrue(mpl.contains("Mozilla Public License Version 2.0"))
        XCTAssertTrue(mpl.contains("Exhibit A"))
    }

    func test_sourceLinks_areValidURLs() {
        XCTAssertNotNil(URL(string: BundledLicense.open62541Source))
        XCTAssertNotNil(URL(string: BundledLicense.open62541Changes))
    }
}
