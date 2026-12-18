//
//  EventLogStoreTests.swift
//  OPC_playerTests
//
//  Event log of a connection: delta intake, own size limit, cached rows, alarm counter
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class EventLogStoreTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func event(_ index: Int, severity: UInt16 = 100, fields: [String: OPCUAVariant] = [:],
                       condition: OPCUANodeId? = nil) -> OPCUAEvent {
        OPCUAEvent(sourceNode: .server, eventType: "i=2041", message: "Event \(index)", severity: severity,
                   timestamp: t0.addingTimeInterval(Double(index)), fields: fields,
                   conditionId: condition, eventId: condition == nil ? nil : Data([UInt8(index & 0xFF)]))
    }

    private func query(search: String = "", severity: OPCUAEvent.SeverityLevel? = nil) -> EventLogStore.RowQuery {
        EventLogStore.RowQuery(severity: severity, state: .all, search: search,
                               sortOrder: [KeyPathComparator(\EventRow.time, order: .reverse)], typeNameToken: 0)
    }

    private func row(_ event: OPCUAEvent, _ sequence: Int, search: String = "") -> EventRow? {
        if !search.isEmpty && !event.message.localizedCaseInsensitiveContains(search) { return nil }
        return EventRow(id: event.id.uuidString, event: event, time: event.timestamp, severity: Int(event.severity),
                        source: "", message: event.message, typeName: "", conditionName: "", stateRank: 4,
                        isCleared: false, sequence: sequence)
    }

    /// The service publishes each batch (`latestEvents`): a batch larger
    /// than its short rolling list arrives complete.
    func test_largeBatch_isKeptWhole() {
        let store = EventLogStore()
        store.sizeLimit = { 1_000 }
        store.append((0..<300).map { event($0) })
        store.append((300..<301).map { event($0) })
        XCTAssertEqual(store.count, 301)
        XCTAssertEqual(store.events.first?.message, "Event 300")
        XCTAssertEqual(store.events.last?.message, "Event 0")
    }

    func test_logSize_trimsTheOldest() {
        let store = EventLogStore()
        store.sizeLimit = { 100 }
        let oldest = event(-1)
        store.append([oldest])
        for i in 0..<300 { store.append([event(i)]) }
        XCTAssertGreaterThanOrEqual(store.count, 100)
        XCTAssertLessThanOrEqual(store.count, 110)
        XCTAssertEqual(store.events.first?.message, "Event 299")
        // Lookup by id: trimmed events are gone, kept ones are found.
        XCTAssertNil(store.event(id: oldest.id))
        if let last = store.events.last {
            XCTAssertEqual(store.event(id: last.id)?.id, last.id)
        }
    }

    func test_emptyServiceList_clearsTheLog() {
        let store = EventLogStore()
        store.append([event(1)])
        store.selection = ["x"]
        store.serviceListEmptied()
        XCTAssertTrue(store.isEmpty)
        XCTAssertTrue(store.selection.isEmpty)
    }

    func test_rows_incrementalMerge_matchesFullBuild() {
        let store = EventLogStore()
        store.sizeLimit = { 50 }
        store.append((0..<20).map { event($0) })
        let q = query()
        XCTAssertEqual(store.rows(for: q, makeRow: { row($0, $1) }).count, 20)

        // New events are merged in; trimmed ones drop out.
        store.append((20..<60).map { event($0) })
        let merged = store.rows(for: q, makeRow: { row($0, $1) })
        let fresh = EventLogStore()
        fresh.sizeLimit = { 1_000 }
        fresh.append(store.events.reversed())
        let full = fresh.rows(for: q, makeRow: { row($0, $1) })
        XCTAssertEqual(merged.map(\.message), full.map(\.message))
        XCTAssertEqual(merged.first?.message, "Event 59")
        XCTAssertEqual(merged.count, store.count)
    }

    func test_rows_cacheFollowsQuery() {
        let store = EventLogStore()
        store.append((0..<10).map { event($0) })
        XCTAssertEqual(store.rows(for: query(search: "Event 1"), makeRow: { row($0, $1, search: "Event 1") }).count, 1)
        XCTAssertEqual(store.rows(for: query(), makeRow: { row($0, $1) }).count, 10)
    }

    func test_history_ofCondition() {
        let store = EventLogStore()
        let condition = OPCUANodeId(namespaceIndex: 2, numericId: 7)
        store.append([event(1, condition: condition), event(2), event(3, condition: condition)])
        XCTAssertEqual(store.history(conditionKey: condition.toString()).map(\.message), ["Event 3", "Event 1"])
    }

    func test_highSeverity_requestsAttention() {
        let store = EventLogStore()
        var requested: [UInt16] = []
        store.attentionThreshold = { 700 }
        store.requestAttention = { requested.append($0) }
        store.append([event(1, severity: 300), event(2, severity: 500)])
        XCTAssertTrue(requested.isEmpty)
        store.append([event(3, severity: 300), event(4, severity: 800)])
        XCTAssertEqual(requested, [800])
        store.attentionThreshold = { 0 }
        store.append([event(5, severity: 1000)])
        XCTAssertEqual(requested, [800])
    }

    func test_unacknowledgedCount() {
        let unacked = event(1, fields: ["AckedState/Id": OPCUAVariant(value: false, type: .boolean)])
        let acked = event(2, fields: ["AckedState/Id": OPCUAVariant(value: true, type: .boolean)])
        let notRetained = event(3, fields: ["AckedState/Id": OPCUAVariant(value: false, type: .boolean),
                                            "Retain": OPCUAVariant(value: false, type: .boolean)])
        XCTAssertEqual(EventAlarmSummary.unacknowledgedCount(in: [unacked, acked, notRetained, event(4)]), 1)
    }

    // Reconnect and bulk actions

    func test_emptyEmission_whileReconnecting_keepsTheLog() {
        let store = EventLogStore()
        let e1 = event(1), e2 = event(2)
        store.append([e1])
        store.selection = [e1.id.uuidString]
        // Manual reconnect: the service empties its list while restoring.
        store.serviceListEmptied(keepLog: true)
        XCTAssertEqual(store.count, 1)
        XCTAssertEqual(store.selection, [e1.id.uuidString])
        // The new session's first batch is appended.
        store.append([e2])
        XCTAssertEqual(store.events.map(\.message), ["Event 2", "Event 1"])
        // A real clear (or disconnect) still empties it.
        store.serviceListEmptied()
        XCTAssertTrue(store.isEmpty)
    }

    // Events without a Time field

    private func untimed(_ index: Int) -> OPCUAEvent {
        // Received "now": newer than every timed event of the test.
        OPCUAEvent(sourceNode: .server, eventType: "i=2041", message: "Untimed \(index)",
                   timestamp: t0.addingTimeInterval(10_000 + Double(index)), hasTimestamp: false)
    }

    private func timedRow(_ event: OPCUAEvent, _ sequence: Int) -> EventRow? {
        EventRow(id: event.id.uuidString, event: event, time: event.timestamp, severity: Int(event.severity),
                 source: "", message: event.message, typeName: "", conditionName: "", stateRank: 4,
                 isCleared: false, sequence: sequence, hasTime: event.hasTimestamp)
    }

    func test_untimedEvents_sortLast_inBothDirections() {
        let store = EventLogStore()
        store.append([event(1), untimed(1), event(2)])
        let newestFirst = store.rows(for: query(), makeRow: timedRow)
        XCTAssertEqual(newestFirst.map(\.message), ["Event 2", "Event 1", "Untimed 1"])
        var oldestFirst = query()
        oldestFirst.sortOrder = [KeyPathComparator(\EventRow.time, order: .forward)]
        XCTAssertEqual(store.rows(for: oldestFirst, makeRow: timedRow).map(\.message),
                       ["Event 1", "Event 2", "Untimed 1"])
        // Merged in later, they still go last.
        store.append([untimed(2), event(3)])
        XCTAssertEqual(store.rows(for: query(), makeRow: timedRow).map(\.message),
                       ["Event 3", "Event 2", "Event 1", "Untimed 2", "Untimed 1"])
        // Sorted by another column, they are ordinary rows.
        var bySeverity = query()
        bySeverity.sortOrder = [KeyPathComparator(\EventRow.severity)]
        XCTAssertEqual(store.rows(for: bySeverity, makeRow: timedRow).count, 5)
    }

    func test_uniqueSources_keepFirstOccurrence() {
        let area = OPCUANodeId(namespaceIndex: 2, numericId: 50)
        let events = [
            OPCUAEvent(sourceNode: area, eventType: "i=2041"),
            OPCUAEvent(sourceNode: .server, eventType: "i=2041"),
            OPCUAEvent(sourceNode: area, eventType: "i=2041"),
            OPCUAEvent(sourceNode: OPCUANodeId(numericId: 0), eventType: "i=2041"),
        ]
        XCTAssertEqual(EventsView.uniqueSources(events).map(\.nodeId), [area, .server])
    }

    func test_uniqueConditions_sendOneCallPerAlarm() {
        let alarm = OPCUANodeId(namespaceIndex: 2, numericId: 10)
        let other = OPCUANodeId(namespaceIndex: 2, numericId: 11)
        let unacked: [String: OPCUAVariant] = ["AckedState/Id": OPCUAVariant(value: false, type: .boolean)]
        // Three log rows of one alarm, one of another, one plain event.
        let rows = [event(1, fields: unacked, condition: alarm), event(2, fields: unacked, condition: alarm),
                    event(3, fields: unacked, condition: other), event(4, fields: unacked, condition: alarm),
                    event(5)]
        let latest = event(9, fields: unacked, condition: alarm)
        let resolved = EventsView.uniqueConditions(rows) { $0.conditionKey == latest.conditionKey ? latest : $0 }
        XCTAssertEqual(resolved.map(\.message), ["Event 9", "Event 3", "Event 5"])
        // The current EventId is the one sent.
        XCTAssertEqual(resolved.first?.eventId, latest.eventId)
        XCTAssertEqual(resolved.filter(EventsView.needsAcknowledge).count, 2)
    }
}
