//
//  AttentionRulesTests.swift
//  OPC_playerTests
//
//  Rules of the app notifier: which state changes count as a connection
//  loss, which events are announced (once per condition), and the badge.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class AttentionRulesTests: XCTestCase {

    private func condition(_ id: UInt32, severity: UInt16, active: Bool, acked: Bool) -> OPCUAEvent {
        OPCUAEvent(sourceNode: OPCUANodeId(namespaceIndex: 1, numericId: 100 + id), eventType: "i=2915",
                   message: "Alarm \(id)", severity: severity,
                   fields: ["ActiveState/Id": OPCUAVariant(typedValue: .boolean(active), type: .boolean),
                            "AckedState/Id": OPCUAVariant(typedValue: .boolean(acked), type: .boolean)],
                   conditionId: OPCUANodeId(namespaceIndex: 1, numericId: id), eventId: Data([1]))
    }

    func test_phase_mapsStates() {
        XCTAssertEqual(AttentionRules.phase(state: .connected, reconnecting: false), .connected)
        XCTAssertEqual(AttentionRules.phase(state: .disconnected, reconnecting: true), .reconnecting)
        XCTAssertEqual(AttentionRules.phase(state: .disconnected, reconnecting: false), .idle)
        XCTAssertEqual(AttentionRules.phase(state: .error("x"), reconnecting: false), .failed)
        XCTAssertEqual(AttentionRules.phase(state: .connecting, reconnecting: false), .connecting)
        XCTAssertTrue(AttentionRules.Phase.failed.isDisrupted)
        XCTAssertFalse(AttentionRules.Phase.idle.isDisrupted)
    }

    func test_isLoss_onlyForDropsOfALiveSession() {
        XCTAssertTrue(AttentionRules.isLoss(from: .connected, to: .reconnecting))
        XCTAssertTrue(AttentionRules.isLoss(from: .reconnecting, to: .failed), "Reconnect stopped")
        XCTAssertFalse(AttentionRules.isLoss(from: .connecting, to: .failed), "A failed first attempt is no loss")
        XCTAssertFalse(AttentionRules.isLoss(from: .connected, to: .idle), "Disconnect on purpose")
    }

    /// The service's real sequence: .connected → .lost (reconnecting) →
    /// .reconnectStopped (disconnected, not reconnecting, error kept, client kept).
    func test_reconnectStopped_isAFailureNotADisconnect() {
        let connected = AttentionRules.phase(state: .connected, reconnecting: false)
        let lost = AttentionRules.phase(state: .disconnected, reconnecting: true)
        let stoppedFlag = AttentionRules.reconnectStopped(state: .disconnected, reconnecting: false,
                                                          lastError: "BadTooManySessions", hasClient: true)
        XCTAssertTrue(stoppedFlag)
        let stopped = AttentionRules.phase(state: .disconnected, reconnecting: false, reconnectStopped: stoppedFlag)
        XCTAssertEqual(stopped, .failed)
        XCTAssertTrue(stopped.isDisrupted, "Dock badge and status bar count it")
        XCTAssertTrue(AttentionRules.isLoss(from: connected, to: lost))
        XCTAssertTrue(AttentionRules.isLoss(from: lost, to: stopped), "The stop is reported at once")

        // Retry Now after the stop: the same outage, no second loss.
        XCTAssertFalse(AttentionRules.isLoss(from: stopped, to: lost))

        // A real disconnect drops the client and clears the error: idle.
        let disconnectedFlag = AttentionRules.reconnectStopped(state: .disconnected, reconnecting: false,
                                                               lastError: nil, hasClient: false)
        XCTAssertFalse(disconnectedFlag)
        XCTAssertEqual(AttentionRules.phase(state: .disconnected, reconnecting: false, reconnectStopped: disconnectedFlag), .idle)
        XCTAssertFalse(AttentionRules.reconnectStopped(state: .disconnected, reconnecting: false,
                                                       lastError: "x", hasClient: false))
        XCTAssertFalse(AttentionRules.reconnectStopped(state: .disconnected, reconnecting: true,
                                                       lastError: "x", hasClient: true))
        XCTAssertEqual(ConnectionLight.phase(for: .disconnected, reconnecting: false, reconnectStopped: true), .failed)
    }

    func test_reconnectStopped_freshViewModelIsNotStopped() {
        let viewModel = TestEnvironment.mainViewModel()
        XCTAssertFalse(AttentionRules.reconnectStopped(viewModel))
        XCTAssertEqual(AttentionRules.phase(of: viewModel), .idle)
    }

    func test_newAlarms_announcesActiveUnackedOnceAndAgainAfterClearing() {
        var notified = Set<String>()
        let first = condition(1, severity: 800, active: true, acked: false)
        var events = [first]
        XCTAssertEqual(AttentionRules.newAlarms(in: events, after: nil, minSeverity: 700, notified: &notified).count, 1)

        // The same condition again (e.g. a comment): no second notification.
        let repeated = condition(1, severity: 800, active: true, acked: false)
        events.insert(repeated, at: 0)
        XCTAssertTrue(AttentionRules.newAlarms(in: events, after: first.id, minSeverity: 700, notified: &notified).isEmpty)

        // Acknowledged, then active again: announced again.
        let acked = condition(1, severity: 800, active: true, acked: true)
        events.insert(acked, at: 0)
        XCTAssertTrue(AttentionRules.newAlarms(in: events, after: repeated.id, minSeverity: 700, notified: &notified).isEmpty)
        let again = condition(1, severity: 800, active: true, acked: false)
        events.insert(again, at: 0)
        XCTAssertEqual(AttentionRules.newAlarms(in: events, after: acked.id, minSeverity: 700, notified: &notified).count, 1)
    }

    func test_newAlarms_respectsSeverityAndSkipsRefreshEvents() {
        var notified = Set<String>()
        let low = condition(2, severity: 300, active: true, acked: false)
        let plainHigh = OPCUAEvent(sourceNode: OPCUANodeId(numericId: 2253), eventType: "i=2041",
                                   message: "Plain", severity: 900)
        let refresh = OPCUAEvent(sourceNode: OPCUANodeId(numericId: 2253), eventType: "i=2787", severity: 1000)
        let result = AttentionRules.newAlarms(in: [refresh, plainHigh, low], after: nil, minSeverity: 700,
                                              notified: &notified)
        XCTAssertEqual(result.map(\.message), ["Plain"])
    }

    func test_activeAlarmCount_andBadge() {
        let conditions = [condition(1, severity: 800, active: true, acked: false),
                          condition(2, severity: 800, active: true, acked: true),
                          condition(3, severity: 800, active: false, acked: false)]
        XCTAssertEqual(AttentionRules.activeAlarmCount(conditions), 1)
        XCTAssertEqual(AttentionRules.badgeLabel(alarms: 2, disrupted: 1, enabled: true), "2")
        XCTAssertEqual(AttentionRules.badgeLabel(alarms: 0, disrupted: 1, enabled: true), "!")
        XCTAssertNil(AttentionRules.badgeLabel(alarms: 0, disrupted: 0, enabled: true))
        XCTAssertNil(AttentionRules.badgeLabel(alarms: 5, disrupted: 0, enabled: false))
        XCTAssertEqual(AttentionRules.badgeLabel(alarms: 1500, disrupted: 0, enabled: true), "999+")
    }

    func test_reconnectTexts() {
        let now = Date()
        XCTAssertEqual(ReconnectText.nextTry(now.addingTimeInterval(9.2), now: now), String(localized: "next try in \(10) s"))
        XCTAssertEqual(ReconnectText.nextTry(now.addingTimeInterval(-1), now: now), String(localized: "trying now"))
        XCTAssertNil(ReconnectText.nextTry(nil, now: now))
        XCTAssertEqual(ReconnectText.attempt(3), String(localized: "Reconnecting… attempt \(3)"))
    }
}
