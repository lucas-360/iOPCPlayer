//
//  ServerHistoryPagingTests.swift
//  OPC_playerTests
//
//  "Load More" of the server history view: a follow-up read starts at the
//  last timestamp shown, so the values sharing it must not appear twice.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class ServerHistoryPagingTests: XCTestCase {

    private struct Sample: Equatable {
        let time: Date?
        let tag: String
    }

    private func at(_ seconds: TimeInterval, _ tag: String) -> Sample {
        Sample(time: Date(timeIntervalSince1970: seconds), tag: tag)
    }

    func test_repeatedValuesAtTheResumeTimestamp_areSkippedOnce() {
        let loaded = [at(1, "a"), at(2, "b"), at(2, "c")]
        let next = [at(2, "b"), at(2, "c"), at(2, "d"), at(3, "e")]
        let fresh = DataHistoryView.droppingRepeated(next, after: loaded) { $0.time }
        XCTAssertEqual(fresh.map(\.tag), ["d", "e"], "Two values at t=2 were loaded already; the third is new")
    }

    func test_readThatStartsAfterTheLastTimestamp_keepsEverything() {
        let loaded = [at(1, "a"), at(2, "b")]
        let next = [at(3, "c"), at(4, "d")]
        XCTAssertEqual(DataHistoryView.droppingRepeated(next, after: loaded) { $0.time }.map(\.tag), ["c", "d"])
    }

    func test_nothingLoadedOrNoTimestamp_keepsTheBatch() {
        let next = [at(1, "a")]
        XCTAssertEqual(DataHistoryView.droppingRepeated(next, after: []) { $0.time }, next)
        let untimed = [Sample(time: nil, tag: "x")]
        XCTAssertEqual(DataHistoryView.droppingRepeated(next, after: untimed) { $0.time }, next)
    }

    func test_historyTime_prefersTheSourceTimestamp() {
        let source = Date(timeIntervalSince1970: 10)
        let server = Date(timeIntervalSince1970: 20)
        let both = OPCUADataValue(value: OPCUAVariant(value: 1.0, type: .double), status: .good,
                                  sourceTimestamp: source, serverTimestamp: server)
        XCTAssertEqual(DataHistoryView.historyTime(both), source)
        let serverOnly = OPCUADataValue(value: OPCUAVariant(value: 1.0, type: .double), status: .good,
                                        sourceTimestamp: nil, serverTimestamp: server)
        XCTAssertEqual(DataHistoryView.historyTime(serverOnly), server)
    }
}
