//
//  ExplorerModelTests.swift
//  OPC_playerTests
//
//  Data Points details from server data, exports, program state identity
//  and the per-connection explorer store
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class ExplorerModelTests: XCTestCase {
    private func value(_ typed: VariantValue, _ type: OPCUABuiltinType, status: UInt32 = 0) -> OPCUADataValue {
        OPCUADataValue(value: OPCUAVariant(typedValue: typed, type: type), status: OPCUAStatusCode(code: status))
    }

    private func attributes(type: VariantValue = .nodeId("i=11"), rank: OPCUADataValue? = nil,
                            access: OPCUADataValue? = nil, userAccess: OPCUADataValue? = nil) -> [OPCUADataValue] {
        [value(type, .nodeId),
         rank ?? value(.int32(-1), .int32),
         access ?? value(.byte(3), .byte),
         userAccess ?? value(.byte(3), .byte),
         value(.localizedText("Setpoint"), .localizedText)]
    }

    // Details from untrusted server data

    func test_details_valueRankOutOfInt32Range_doesNotCrash() throws {
        let details = try XCTUnwrap(DataPointDetails(attributes: attributes(rank: value(.uint32(0xFFFF_FFFF), .uint32))))
        XCTAssertEqual(details.valueRank, -1)
    }

    func test_details_valueRankNaN_isScalar() throws {
        let details = try XCTUnwrap(DataPointDetails(attributes: attributes(rank: value(.double(.nan), .double))))
        XCTAssertEqual(details.valueRank, -1)
    }

    func test_details_accessLevelUInt64Max_fallsBackToUserAccess() throws {
        let details = try XCTUnwrap(DataPointDetails(attributes: attributes(
            access: value(.uint64(.max), .uint64), userAccess: value(.byte(1), .byte))))
        XCTAssertEqual(details.access, .read)
    }

    func test_details_accessIsAccessLevelAndUserAccessLevel() throws {
        let details = try XCTUnwrap(DataPointDetails(attributes: attributes(
            access: value(.byte(3), .byte), userAccess: value(.byte(1), .byte))))
        XCTAssertEqual(details.access, .read)
        XCTAssertFalse(details.access.isWritable)
    }

    func test_details_unreadableAccess_isNotLoading() throws {
        let bad: UInt32 = 0x8035_0000 // BadAttributeIdInvalid
        let details = try XCTUnwrap(DataPointDetails(attributes: attributes(
            access: value(.null, .byte, status: bad), userAccess: value(.null, .byte, status: bad))))
        XCTAssertEqual(details.access, .unreadable)
        XCTAssertTrue(details.access.mayWrite, "unknown access still offers Write (the sheet reads again)")
        XCTAssertTrue(DataPointDetails.unavailable.isUnavailable)
    }

    func test_details_doNotReadTheValue() {
        XCTAssertFalse(DataPointDetails.attributes.contains(13))
    }

    // Export

    func test_exportField_quotesAndGuardsFormulas() {
        XCTAssertEqual(DataPointExport.field("a,b", separator: ","), "\"a,b\"")
        XCTAssertEqual(DataPointExport.field("say \"hi\"", separator: ","), "\"say \"\"hi\"\"\"")
        XCTAssertEqual(DataPointExport.field("=SUM(A1)", separator: ","), "'=SUM(A1)")
        XCTAssertEqual(DataPointExport.field("-12.5", separator: ","), "-12.5")
        XCTAssertEqual(DataPointExport.line(["a", "b\tc"], separator: "\t"), "a\t\"b\tc\"")
    }

    // Program state

    func test_programState_fromStateIdNotText() {
        XCTAssertEqual(ProgramStateKind(stateId: "i=2402", text: "Läuft"), .running)
        XCTAssertEqual(ProgramStateKind(stateId: "i=2406", text: "Something"), .halted)
        XCTAssertEqual(ProgramStateKind(stateId: "i=2400", text: nil), .ready)
        XCTAssertEqual(ProgramStateKind(stateId: "i=2404", text: nil), .suspended)
    }

    func test_programState_textFallbackKnowsGerman() {
        XCTAssertEqual(ProgramStateKind(stateId: nil, text: "Läuft"), .running)
        XCTAssertEqual(ProgramStateKind(stateId: nil, text: "Angehalten"), .halted)
        XCTAssertEqual(ProgramStateKind(stateId: nil, text: "Bereit"), .ready)
        XCTAssertEqual(ProgramStateKind(stateId: nil, text: "Vendor42"), .other)
    }

    // Store

    func test_store_keepsOneContextPerConnection() {
        let pool = TestEnvironment.pool()
        let first = pool.active
        let context = ExplorerStore.shared.context(for: first, in: pool)
        XCTAssertTrue(ExplorerStore.shared.context(for: first, in: pool) === context)
        XCTAssertTrue(context.dataPoints.crawler === context.crawler, "one scan for both windows")
        XCTAssertTrue(context.methods.crawler === context.crawler)
    }

    func test_disconnectedConnection_doesNotScan() {
        let pool = TestEnvironment.pool()
        let context = ExplorerStore.shared.context(for: pool.active, in: pool)
        XCTAssertEqual(ExplorerConnectionContext.phase(of: pool.activeViewModel), .disconnected)
        context.sync(for: .dataPoints)
        XCTAssertFalse(context.crawler.hasStarted)
    }

    // Window lifecycle

    func test_reset_doesNotFakeAClosedWindow() {
        let model = DataPointExplorerModel(crawler: AddressSpaceCrawler())
        model.windowDidAppear()
        model.reset()
        XCTAssertFalse(model.isSuspended, "another server in the slot keeps the open window loading")
    }

    func test_sceneVisible_doesNotUndoAClose() {
        let model = DataPointExplorerModel(crawler: AddressSpaceCrawler())
        model.windowDidAppear()
        model.setWindowHidden(true)
        XCTAssertTrue(model.isSuspended)
        model.suspend()
        model.setWindowHidden(false)
        XCTAssertTrue(model.isSuspended, "only reopening the window resumes reads")
        model.windowDidAppear()
        XCTAssertFalse(model.isSuspended)
    }

    func test_store_pruneReleasesRemovedConnections() {
        let pool = TestEnvironment.pool()
        let context = ExplorerStore.shared.context(for: pool.active, in: pool)
        ExplorerStore.shared.prune(keeping: [])
        XCTAssertFalse(ExplorerStore.shared.context(for: pool.active, in: pool) === context)
    }

    func test_scanIssues_emptyWhenNothingStarted() {
        XCTAssertEqual(ExplorerScanIssue.issues(of: AddressSpaceCrawler()), [])
    }
}
