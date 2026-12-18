//
//  BrowserActionsTests.swift
//  OPC_playerTests
//
//  Browser logic without a server: matrix shapes for the write editor,
//  type labels with a shape, method status classification, history
//  requests and the search index invalidation.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class BrowserActionsTests: XCTestCase {

    // Matrix shape

    func test_matrixShape_prefersValueDimensions() {
        XCTAssertEqual(MatrixShape.dimensions(value: [3, 4], declared: [0, 0], valueRank: 2), [3, 4])
        // Unknown declared lengths and no value shape: no matrix editor.
        XCTAssertNil(MatrixShape.dimensions(value: [], declared: [0, 4], valueRank: 2))
        // Fully known declared shape of the same rank.
        XCTAssertEqual(MatrixShape.dimensions(value: nil, declared: [2, 5], valueRank: 2), [2, 5])
        XCTAssertNil(MatrixShape.dimensions(value: nil, declared: [2, 5], valueRank: 3), "Rank mismatch")
        // ValueRank Any / OneOrMoreDimensions carry the value's shape.
        XCTAssertEqual(MatrixShape.dimensions(value: [2, 2, 2], declared: [], valueRank: -2), [2, 2, 2])
        XCTAssertEqual(MatrixShape.dimensions(value: [2, 3], declared: [], valueRank: 0), [2, 3])
    }

    func test_matrixShape_ignoresScalarsAndOneDimension() {
        XCTAssertNil(MatrixShape.dimensions(value: [3, 4], declared: [], valueRank: -1))
        XCTAssertNil(MatrixShape.dimensions(value: [3, 4], declared: [], valueRank: 1))
        XCTAssertNil(MatrixShape.dimensions(value: [3, 4], declared: [], valueRank: -3))
        XCTAssertNil(MatrixShape.dimensions(value: [12], declared: [], valueRank: 0))
        XCTAssertNil(MatrixShape.dimensions(value: [3, 0], declared: [], valueRank: 2), "Empty dimension")
        XCTAssertNil(MatrixShape.dimensions(value: [UInt32.max, 2], declared: [], valueRank: 2), "No Int32")
    }

    func test_matrixShape_elementCountIsBounded() {
        XCTAssertEqual(MatrixShape.elementCount([3, 4]), 12)
        XCTAssertNil(MatrixShape.elementCount([]))
        XCTAssertNil(MatrixShape.elementCount([3, 0]))
        XCTAssertNil(MatrixShape.elementCount([Int32.max, Int32.max, Int32.max]), "Over the limit")
        XCTAssertEqual(MatrixShape.elementCount([100, 100]), 10_000)
        XCTAssertNil(MatrixShape.elementCount([100, 101]))
    }

    // Type labels

    func test_shapeSuffix() {
        XCTAssertEqual(MethodValueFormatting.shapeSuffix(isArray: true, arrayDimensions: [3, 4]), "[3×4]")
        XCTAssertEqual(MethodValueFormatting.shapeSuffix(isArray: true, arrayDimensions: [2, 0, 5]), "[2×?×5]")
        XCTAssertEqual(MethodValueFormatting.shapeSuffix(isArray: true, arrayDimensions: []), "[]")
        XCTAssertEqual(MethodValueFormatting.shapeSuffix(isArray: false, arrayDimensions: []), "")
        XCTAssertTrue(MethodValueFormatting.typeLabel("i=11", valueRank: 2, arrayDimensions: [3, 4]).hasSuffix("[3×4]"))
        XCTAssertEqual(MethodValueFormatting.typeLabel("i=11", valueRank: 1, arrayDimensions: [5]),
                       MethodValueFormatting.typeLabel("i=11", valueRank: 1))
    }

    // Method status

    func test_methodStatus_qualified() {
        XCTAssertFalse(MethodCallSession.isQualified(OPCUAStatusCode(code: 0)))
        XCTAssertTrue(MethodCallSession.isQualified(OPCUAStatusCode(code: 0x4000_0000)), "Uncertain")
        XCTAssertTrue(MethodCallSession.isQualified(OPCUAStatusCode(code: 0x0030_0000)), "Good with a sub-code")
        XCTAssertFalse(MethodCallSession.isQualified(OPCUAStatusCode(code: 0x8000_0000)), "Bad is an error")

        let outcome = MethodCallSession.Outcome(date: .now, outputs: [], errorMessage: nil, duration: .zero,
                                                status: OPCUAStatusCode(code: 0x4000_0000))
        XCTAssertTrue(outcome.hasQualifiedStatus)
        XCTAssertTrue(outcome.succeeded)
        let plain = MethodCallSession.Outcome(date: .now, outputs: [], errorMessage: nil, duration: .zero)
        XCTAssertFalse(plain.hasQualifiedStatus)
    }

    // History hand-off

    func test_openServerHistory_handsAllNodesToTheHistoryTab() throws {
        let navigation = TestEnvironment.navigationState()
        let a = OPCUANodeId(namespaceIndex: 2, numericId: 1)
        let b = OPCUANodeId(namespaceIndex: 2, stringId: "B")
        BrowserNodeActions.openServerHistory([(a, "A"), (b, "B")], in: navigation)
        XCTAssertEqual(navigation.selectedTab, .history)
        let request = try XCTUnwrap(navigation.takeHistoryRequest())
        XCTAssertEqual(request.nodeIds, [a, b])
        XCTAssertEqual(request.displayNames, ["A", "B"])
        XCTAssertEqual(request.source, .server)
        XCTAssertNil(request.range)

        navigation.selectedTab = .browser
        BrowserNodeActions.openServerHistory([], in: navigation)
        XCTAssertNil(navigation.historyRequest, "Nothing to read")
        XCTAssertEqual(navigation.selectedTab, .browser)
    }

    // Search index

    func test_searchIndex_resetOfEmptyIndexNeedsNoRebuild() {
        let index = AddressSpaceIndex()
        let invalidation = index.invalidation
        XCTAssertNil(index.rebuildDue, "Nothing ran yet: no wait")
        index.reset()
        XCTAssertFalse(index.needsRebuild)
        XCTAssertFalse(index.isOutdated)
        XCTAssertEqual(index.invalidation, invalidation, "Nothing indexed, no re-search")
        XCTAssertFalse(index.rebuild(identity: "x", service: TestEnvironment.service()))
        var ran = false
        XCTAssertFalse(index.scheduleRebuild { ran = true })
        XCTAssertFalse(ran)
        index.discard()
        XCTAssertFalse(index.needsRebuild)
    }

    // Matrix shape across refreshes

    func test_matrixShape_retainedForTheSameNode() {
        let a = OPCUANodeId(namespaceIndex: 2, numericId: 1)
        let b = OPCUANodeId(namespaceIndex: 2, numericId: 2)
        XCTAssertEqual(MatrixShape.retained(live: [3, 4], kept: nil, nodeId: a), [3, 4])
        // A refresh without a value keeps the editor (and its draft).
        XCTAssertEqual(MatrixShape.retained(live: nil, kept: (a, [3, 4]), nodeId: a), [3, 4])
        // A new shape from the server wins.
        XCTAssertEqual(MatrixShape.retained(live: [2, 2], kept: (a, [3, 4]), nodeId: a), [2, 2])
        // Never the shape of another node.
        XCTAssertNil(MatrixShape.retained(live: nil, kept: (a, [3, 4]), nodeId: b))
    }

    // Read-only calls

    func test_readOnly_allowsOnlyMethodsThatChangeNothing() {
        let conditionRefresh = OPCUANodeId(numericId: 3875)
        let getMonitoredItems = OPCUANodeId(numericId: 11492)
        let custom = OPCUANodeId(namespaceIndex: 1, numericId: 1005)
        XCTAssertTrue(BrowserNodeActions.canCall(custom, readOnly: false))
        XCTAssertFalse(BrowserNodeActions.canCall(custom, readOnly: true))
        XCTAssertTrue(BrowserNodeActions.canCall(conditionRefresh, readOnly: true))
        XCTAssertTrue(BrowserNodeActions.canCall(OPCUANodeId(numericId: 12912), readOnly: true))
        XCTAssertTrue(BrowserNodeActions.canCall(getMonitoredItems, readOnly: true))
    }
}
