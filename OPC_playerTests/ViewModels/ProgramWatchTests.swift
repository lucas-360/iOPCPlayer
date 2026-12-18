//
//  ProgramWatchTests.swift
//  OPC_playerTests
//
//  Program state from the batches of a hidden value watch: every queued
//  transition is listed once, start values repeat nothing
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class ProgramWatchTests: XCTestCase {
    private typealias Model = MethodExplorerModel

    private let current = OPCUANodeId(namespaceIndex: 1, stringId: "P.CurrentState")
    private let currentId = OPCUANodeId(namespaceIndex: 1, stringId: "P.CurrentState.Id")
    private let last = OPCUANodeId(namespaceIndex: 1, stringId: "P.LastTransition")
    private let time = OPCUANodeId(namespaceIndex: 1, stringId: "P.LastTransition.TransitionTime")
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private var nodes: Model.StateNodes {
        Model.StateNodes(current: current, currentId: currentId, last: last, transitionTime: time)
    }

    private func text(_ text: String) -> OPCUADataValue {
        OPCUADataValue(value: OPCUAVariant(typedValue: .localizedText(text), type: .localizedText),
                       status: OPCUAStatusCode(code: 0))
    }

    private func id(_ id: String) -> OPCUADataValue {
        OPCUADataValue(value: OPCUAVariant(typedValue: .nodeId(id), type: .nodeId), status: OPCUAStatusCode(code: 0))
    }

    private func date(_ offset: TimeInterval) -> OPCUADataValue {
        OPCUADataValue(value: OPCUAVariant(typedValue: .dateTime(t0.addingTimeInterval(offset)), type: .dateTime),
                       status: OPCUAStatusCode(code: 0))
    }

    /// Ready, last transition "HaltedToReady" at t0.
    private func baseline() -> Model.ProgramState {
        Model.applying([current: [text("Ready")], currentId: [id("i=2400")],
                        last: [text("HaltedToReady")], time: [date(0)]], to: nil, nodes: nodes)
    }

    func test_firstBatch_isOnlyTheBaseline() {
        let state = baseline()
        XCTAssertTrue(state.hasBaseline)
        XCTAssertEqual(state.currentState, "Ready")
        XCTAssertEqual(state.kind, .ready)
        XCTAssertEqual(state.lastTransition, "HaltedToReady")
        XCTAssertTrue(state.recentTransitions.isEmpty, "Without a baseline nothing is a new transition")
    }

    func test_startValuesAfterReconnect_repeatNothing() {
        let state = Model.applying([current: [text("Ready")], last: [text("HaltedToReady")], time: [date(0)]],
                                   to: baseline(), nodes: nodes)
        XCTAssertTrue(state.recentTransitions.isEmpty)
    }

    func test_twoTransitionsInOnePublish_areBothListed() {
        let state = Model.applying([
            current: [text("Running"), text("Suspended")],
            currentId: [id("i=2402"), id("i=2404")],
            last: [text("ReadyToRunning"), text("RunningToSuspended")],
            time: [date(1), date(1.2)],
        ], to: baseline(), nodes: nodes)

        XCTAssertEqual(state.recentTransitions.map(\.name), ["RunningToSuspended", "ReadyToRunning"])
        XCTAssertEqual(state.currentState, "Suspended")
        XCTAssertEqual(state.kind, .suspended)
        XCTAssertEqual(state.lastTransition, "RunningToSuspended")
        XCTAssertEqual(state.transitionTime, t0.addingTimeInterval(1.2))
    }

    func test_timeBeforeName_isRenamedWhenTheNameArrives() {
        var state = Model.applying([time: [date(1)]], to: baseline(), nodes: nodes)
        XCTAssertEqual(state.recentTransitions.map(\.name), ["HaltedToReady"], "Listed with the name known so far")
        state = Model.applying([last: [text("ReadyToRunning")]], to: state, nodes: nodes)
        XCTAssertEqual(state.recentTransitions.map(\.name), ["ReadyToRunning"])
        XCTAssertEqual(state.lastTransition, "ReadyToRunning")
    }

    func test_nameBeforeTime_isListedOnceWithItsName() {
        var state = Model.applying([last: [text("ReadyToRunning")]], to: baseline(), nodes: nodes)
        XCTAssertTrue(state.recentTransitions.isEmpty, "Waits for the TransitionTime")
        state = Model.applying([time: [date(1)]], to: state, nodes: nodes)
        XCTAssertEqual(state.recentTransitions.map(\.name), ["ReadyToRunning"])
        // The next name belongs to the next transition, not to this one.
        state = Model.applying([last: [text("RunningToHalted")]], to: state, nodes: nodes)
        XCTAssertEqual(state.recentTransitions.map(\.name), ["ReadyToRunning"])
        state = Model.applying([time: [date(2)]], to: state, nodes: nodes)
        XCTAssertEqual(state.recentTransitions.map(\.name), ["RunningToHalted", "ReadyToRunning"])
    }

    func test_transitionReadMeanwhile_isNotListedTwiceAndOrderStays() {
        var state = baseline()
        // A refresh after a call already saw the newer transition.
        state.recentTransitions = [Model.Transition(name: "RunningToSuspended", time: t0.addingTimeInterval(2))]
        state.transitionTime = t0.addingTimeInterval(2)
        state.lastTransition = "RunningToSuspended"
        state = Model.applying([last: [text("ReadyToRunning"), text("RunningToSuspended")],
                                time: [date(1), date(2)]], to: state, nodes: nodes)
        XCTAssertEqual(state.recentTransitions.map(\.name), ["RunningToSuspended", "ReadyToRunning"])
        XCTAssertEqual(state.lastTransition, "RunningToSuspended", "The newest stays the last transition")
    }

    func test_withoutTransitionTime_everyNameChangeIsATransition() {
        let plain = Model.StateNodes(current: current, currentId: nil, last: last, transitionTime: nil)
        var state = Model.applying([current: [text("Ready")], last: [text("HaltedToReady")]], to: nil, nodes: plain)
        state = Model.applying([last: [text("HaltedToReady")]], to: state, nodes: plain)
        XCTAssertTrue(state.recentTransitions.isEmpty)
        state = Model.applying([last: [text("ReadyToRunning"), text("RunningToHalted")]], to: state, nodes: plain)
        XCTAssertEqual(state.recentTransitions.map(\.name), ["RunningToHalted", "ReadyToRunning"])
    }

    /// The server refused TransitionTime but watches LastTransition: every
    /// name change is listed (the baseline read still had a time).
    func test_refusedTransitionTime_listsTransitionsByName() {
        guard let watched = Model.watchedNodes(nodes, refused: [time]) else {
            return XCTFail("a refused TransitionTime must not stop the watch")
        }
        XCTAssertNil(watched.transitionTime)
        XCTAssertEqual(watched.last, last)
        // Start values repeat the baseline transition.
        var state = Model.applying([current: [text("Ready")], last: [text("HaltedToReady")]],
                                   to: baseline(), nodes: watched)
        XCTAssertTrue(state.recentTransitions.isEmpty)
        state = Model.applying([current: [text("Running")], currentId: [id("i=2402")],
                                last: [text("ReadyToRunning")]], to: state, nodes: watched)
        XCTAssertEqual(state.recentTransitions.map(\.name), ["ReadyToRunning"])
        XCTAssertEqual(state.kind, .running)
        XCTAssertFalse(state.awaitsTransitionTime, "no time will ever come")
    }

    /// Without CurrentState, its Id or LastTransition the watch can't stand in
    /// for polling (the state would freeze).
    func test_refusedStateNodes_fallBackToPolling() {
        XCTAssertNil(Model.watchedNodes(nodes, refused: [current]))
        XCTAssertNil(Model.watchedNodes(nodes, refused: [currentId]))
        XCTAssertNil(Model.watchedNodes(nodes, refused: [last]))
        XCTAssertEqual(Model.watchedNodes(nodes, refused: []), nodes)
        let plain = Model.StateNodes(current: current, currentId: nil, last: last, transitionTime: nil)
        XCTAssertEqual(Model.watchedNodes(plain, refused: [currentId, time]), plain, "absent nodes are not refused")
    }

    func test_history_isCapped() {
        var state = baseline()
        for index in 1...(Model.transitionHistoryLimit + 5) {
            state = Model.applying([last: [text("T\(index)")], time: [date(TimeInterval(index))]],
                                   to: state, nodes: nodes)
        }
        XCTAssertEqual(state.recentTransitions.count, Model.transitionHistoryLimit)
        XCTAssertEqual(state.recentTransitions.first?.name, "T\(Model.transitionHistoryLimit + 5)")
    }

    func test_badValues_neverTrap() {
        let bad = OPCUADataValue(value: OPCUAVariant(typedValue: .null, type: .string), status: OPCUAStatusCode(code: 0x8000_0000))
        let state = Model.applying([current: [bad], currentId: [bad], last: [bad], time: [bad]],
                                   to: baseline(), nodes: nodes)
        XCTAssertNil(state.currentState)
        XCTAssertTrue(state.recentTransitions.isEmpty)
    }
}
