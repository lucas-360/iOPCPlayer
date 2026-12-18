import XCTest
@testable import OPC_player

@MainActor
class OPCUAStatusCodeTests: XCTestCase {

    // Status Classification

    func testGoodStatus() {
        let status = OPCUAStatusCode.good
        XCTAssertTrue(status.isGood)
        XCTAssertFalse(status.isBad)
        XCTAssertFalse(status.isUncertain)
    }

    func testBadStatus() {
        let status = OPCUAStatusCode.badServerNotConnected
        XCTAssertTrue(status.isBad)
        XCTAssertFalse(status.isGood)
        XCTAssertFalse(status.isUncertain)
    }

    func testBadNodeIdUnknown() {
        let status = OPCUAStatusCode.badNodeIdUnknown
        XCTAssertTrue(status.isBad)
        XCTAssertEqual(status.code, 0x80340000)
    }

    func testBadTimeout() {
        let status = OPCUAStatusCode.badTimeout
        XCTAssertTrue(status.isBad)
    }

    func testUncertainStatus() {
        let status = OPCUAStatusCode(code: 0x40000000)
        XCTAssertTrue(status.isUncertain)
        XCTAssertFalse(status.isGood)
        XCTAssertFalse(status.isBad)
    }

    // Description

    func testGoodDescription() {
        XCTAssertEqual(OPCUAStatusCode.good.description, "Good")
    }

    func testBadDescription() {
        let status = OPCUAStatusCode(code: 0x80340000)
        XCTAssertEqual(status.description, "0x80340000")
    }

    // Explanations

    /// Every explained code against the stack's own symbolic name, so a
    /// reason can never sit on the wrong code again.
    private static let expectedNames: [UInt32: String] = [
        0x800C0000: "BadShutdown", 0x80770000: "BadTooManySubscriptions", 0x80850000: "BadRequestTimeout",
        0x80AC0000: "BadConnectionRejected", 0x80CD0000: "BadDialogNotActive",
        0x80CE0000: "BadDialogResponseInvalid", 0x80CF0000: "BadConditionBranchAlreadyAcked",
        0x80D00000: "BadConditionBranchAlreadyConfirmed", 0x80D10000: "BadConditionAlreadyShelved",
        0x80D20000: "BadConditionNotShelved", 0x80D30000: "BadShelvingTimeOutOfRange",
        0x80DB0000: "BadTooManyMonitoredItems", 0x80E60000: "BadSecurityModeInsufficient",
        0x80340000: "BadNodeIdUnknown", 0x803B0000: "BadNotWritable", 0x80280000: "BadSubscriptionIdInvalid",
    ]

    func testExplainedCodes_matchStackNames() {
        for code in OPCUAStatusCode.explainedCodes {
            let status = OPCUAStatusCode(code: code)
            XCTAssertNotNil(OPCUAStatusCode.reason(for: code), String(format: "0x%08X", code))
            XCTAssertTrue(status.name.hasPrefix("Bad"), "\(String(format: "0x%08X", code)) -> \(status.name)")
            XCTAssertTrue(status.explained.hasPrefix(status.name))
        }
        for (code, name) in Self.expectedNames {
            XCTAssertEqual(OPCUAStatusCode(code: code).name, name)
            XCTAssertNotNil(OPCUAStatusCode.reason(for: code), name)
        }
    }

    func testReasons_onTheRightCodes() {
        XCTAssertEqual(OPCUAStatusCode.reason(for: 0x800C0000), String(localized: "The server is shutting down."))
        XCTAssertEqual(OPCUAStatusCode.reason(for: 0x80CF0000), String(localized: "This branch is already acknowledged."))
        XCTAssertEqual(OPCUAStatusCode.reason(for: 0x80D30000), String(localized: "The shelving time is out of range."))
        XCTAssertEqual(OPCUAStatusCode.reason(for: 0x80DB0000), String(localized: "The server has too many monitored items."))
        XCTAssertNil(OPCUAStatusCode.reason(for: 0x80E70000), "Not a code of this stack")
    }

    func testReason_ignoresInfoBits() {
        XCTAssertEqual(OPCUAStatusCode.reason(for: 0x80340000 | 0x0400), OPCUAStatusCode.reason(for: 0x80340000))
    }
}
