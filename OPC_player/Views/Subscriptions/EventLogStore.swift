//
//  EventLogStore.swift
//  OPC_player
//
//  Event log of one connection with its own size limit and incrementally maintained table rows
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit
import Combine

/// The Event Log of one connection. The service keeps only a short rolling
/// list (sized by the data-change setting); this store keeps up to
/// `configuredSize` events, so alarm floods don't push the history out after
/// a hundred entries. View state (search, selection) lives here too, so it
/// survives the Events view being rebuilt during a reconnect.
@MainActor
@Observable
final class EventLogStore {
    /// `@AppStorage` key of the log size.
    static let sizeKey = "events.logSize"
    static let defaultSize = 5_000
    static let sizeRange = 500...50_000
    static let sizeChoices = [1_000, 5_000, 10_000, 25_000, 50_000]

    /// `@AppStorage` key: events at or above this severity bounce the Dock
    /// icon while the app is in the background (0 = off).
    static let attentionSeverityKey = "events.attentionSeverity"
    static let attentionChoices = [0, 500, 700, 900]

    static var configuredSize: Int {
        let stored = UserDefaults.standard.integer(forKey: sizeKey)
        let value = stored == 0 ? defaultSize : stored
        return min(max(value, sizeRange.lowerBound), sizeRange.upperBound)
    }

    /// Chronological (oldest first), so appending a batch is cheap.
    private var entries: [Entry] = []
    /// Bumped whenever `entries` changes.
    private(set) var revision = 0

    // View state kept per connection.
    var searchText = ""
    var selection: Set<EventRow.ID> = []

    /// Event id -> sequence, so lookups by row id stay O(1) in a 50 000 entry log.
    @ObservationIgnored private var sequenceById: [UUID: Int] = [:]
    @ObservationIgnored private var nextSequence = 0
    /// Sequence of the oldest kept entry; everything below was trimmed.
    @ObservationIgnored private var firstSequence = 0
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private var rowCache: RowCache?
    /// Injected in tests; read per batch so a changed setting applies at once.
    @ObservationIgnored var sizeLimit: () -> Int = { EventLogStore.configuredSize }
    /// Called with the highest severity of a batch at or above the setting.
    @ObservationIgnored var requestAttention: (UInt16) -> Void = { _ in
        guard !NSApp.isActive else { return }
        NSApp.requestUserAttention(.informationalRequest)
    }
    @ObservationIgnored var attentionThreshold: () -> Int = {
        UserDefaults.standard.integer(forKey: EventLogStore.attentionSeverityKey)
    }

    private struct Entry {
        let sequence: Int
        let event: OPCUAEvent
    }

    /// Filter, search and sort of the cached rows.
    struct RowQuery: Equatable {
        var severity: OPCUAEvent.SeverityLevel?
        var state: EventStateFilter
        var search: String
        var sortOrder: [KeyPathComparator<EventRow>]
        /// Changes when event type names resolve (they are a column).
        var typeNameToken: Int
    }

    private struct RowCache {
        let query: RowQuery
        let nextSequence: Int
        let firstSequence: Int
        let generation: Int
        var rows: [EventRow]
    }

    /// Bumped on changes other than appending (clear), which invalidate the rows.
    @ObservationIgnored private var generation = 0

    init() {}

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }

    /// Newest first.
    var events: [OPCUAEvent] { entries.reversed().map(\.event) }

    func attach(to service: OPCUAService) {
        cancellables.removeAll()
        // One emission per publish (oldest first): a batch larger than the
        // service's short rolling list arrives complete. dropFirst() skips
        // the replay of the batch received before attaching.
        service.$latestEvents
            .dropFirst()
            .sink { [weak self] batch in self?.append(batch) }
            .store(in: &cancellables)
        // The rolling list going empty means a clear or a closed connection.
        // A manual reconnect closes the session (and empties it) while the
        // service is restoring: the log survives that gap.
        service.$recentEvents
            .sink { [weak self, weak service] recent in
                guard recent.isEmpty else { return }
                self?.serviceListEmptied(keepLog: service?.isRestoringSubscriptions ?? false)
            }
            .store(in: &cancellables)
    }

    /// The service emptied its event list: cleared by the user or the
    /// connection closed. With `keepLog` (reconnect in progress) nothing goes.
    func serviceListEmptied(keepLog: Bool = false) {
        if !keepLog { clear() }
    }

    /// Appends events in chronological order (oldest first).
    func append(_ chronological: some Sequence<OPCUAEvent>) {
        var added = false
        var highest: UInt16 = 0
        for event in chronological {
            entries.append(Entry(sequence: nextSequence, event: event))
            sequenceById[event.id] = nextSequence
            nextSequence += 1
            added = true
            highest = max(highest, event.severity)
        }
        guard added else { return }
        let threshold = attentionThreshold()
        if threshold > 0, Int(highest) >= threshold { requestAttention(highest) }
        // Trim in steps of 10 % so a full log doesn't shift on every batch.
        let limit = max(sizeLimit(), 1)
        if entries.count > limit + limit / 10 {
            let drop = entries.count - limit
            for entry in entries.prefix(drop) { sequenceById[entry.event.id] = nil }
            entries.removeFirst(drop)
            firstSequence = entries.first?.sequence ?? nextSequence
        }
        revision += 1
    }

    func clear() {
        guard !entries.isEmpty else { return }
        entries.removeAll()
        sequenceById.removeAll()
        firstSequence = nextSequence
        generation += 1
        rowCache = nil
        selection = []
        revision += 1
    }

    /// Event by id (also when it is filtered out of the table).
    func event(id: UUID) -> OPCUAEvent? {
        guard let sequence = sequenceById[id] else { return nil }
        let index = sequence - firstSequence
        return entries.indices.contains(index) ? entries[index].event : nil
    }

    func contains(_ id: UUID) -> Bool {
        event(id: id) != nil
    }

    /// Notifications of one condition branch, newest first.
    func history(conditionKey: String) -> [OPCUAEvent] {
        entries.reversed().lazy.map(\.event).filter { $0.conditionKey == conditionKey }
    }

    // Rows

    /// Table rows for `query`. Unchanged inputs return the cached rows; when
    /// only new events arrived, just those are built and merged into the
    /// sorted rows, and trimmed ones are dropped.
    func rows(for query: RowQuery, makeRow: (OPCUAEvent, Int) -> EventRow?) -> [EventRow] {
        if let cache = rowCache, cache.query == query, cache.generation == generation {
            if cache.nextSequence == nextSequence && cache.firstSequence == firstSequence {
                return cache.rows
            }
            var rows = cache.rows
            if cache.firstSequence != firstSequence {
                let first = firstSequence
                rows.removeAll { $0.sequence < first }
            }
            if cache.nextSequence < nextSequence {
                let newRows = buildRows(fromSequence: max(cache.nextSequence, firstSequence),
                                        query: query, makeRow: makeRow)
                rows = EventRow.merge(rows, newRows, using: query.sortOrder)
            }
            rowCache = RowCache(query: query, nextSequence: nextSequence, firstSequence: firstSequence,
                                generation: generation, rows: rows)
            return rows
        }
        let rows = buildRows(fromSequence: firstSequence, query: query, makeRow: makeRow)
        rowCache = RowCache(query: query, nextSequence: nextSequence, firstSequence: firstSequence,
                            generation: generation, rows: rows)
        return rows
    }

    private func buildRows(fromSequence sequence: Int, query: RowQuery,
                           makeRow: (OPCUAEvent, Int) -> EventRow?) -> [EventRow] {
        let startIndex = max(0, min(entries.count, sequence - firstSequence))
        var rows: [EventRow] = []
        rows.reserveCapacity(entries.count - startIndex)
        for entry in entries[startIndex...] {
            if let row = makeRow(entry.event, entry.sequence) { rows.append(row) }
        }
        return EventRow.sorted(rows, using: query.sortOrder)
    }

    /// Merges two row lists sorted by `order` (stable: `existing` first on ties).
    static func merge(_ existing: [EventRow], _ added: [EventRow],
                      using order: [KeyPathComparator<EventRow>]) -> [EventRow] {
        EventRow.merge(existing, added, using: order)
    }
}

// Row order

extension EventRow {
    /// Sorted by the time column, events without a Time field go last in
    /// both directions: their time is only when they were received.
    static func untimedLast(_ order: [KeyPathComparator<EventRow>]) -> Bool {
        order.first?.keyPath == \EventRow.time
    }

    static func sorted(_ rows: [EventRow], using order: [KeyPathComparator<EventRow>]) -> [EventRow] {
        let sorted = rows.sorted(using: order)
        guard untimedLast(order), sorted.contains(where: { !$0.hasTime }) else { return sorted }
        return sorted.filter(\.hasTime) + sorted.filter { !$0.hasTime }
    }

    /// Merges two lists sorted with `sorted(_:using:)` (stable: `existing`
    /// first on ties).
    static func merge(_ existing: [EventRow], _ added: [EventRow],
                      using order: [KeyPathComparator<EventRow>]) -> [EventRow] {
        guard !added.isEmpty else { return existing }
        guard !existing.isEmpty else { return added }
        guard untimedLast(order) else { return mergeSorted(existing, added, order) }
        return mergeSorted(existing.filter(\.hasTime), added.filter(\.hasTime), order)
            + mergeSorted(existing.filter { !$0.hasTime }, added.filter { !$0.hasTime }, order)
    }

    private static func mergeSorted(_ existing: [EventRow], _ added: [EventRow],
                                    _ order: [KeyPathComparator<EventRow>]) -> [EventRow] {
        guard !added.isEmpty else { return existing }
        guard !existing.isEmpty else { return added }
        var result: [EventRow] = []
        result.reserveCapacity(existing.count + added.count)
        var i = 0, j = 0
        while i < existing.count && j < added.count {
            if compare(added[j], existing[i], order) == .orderedAscending {
                result.append(added[j]); j += 1
            } else {
                result.append(existing[i]); i += 1
            }
        }
        result.append(contentsOf: existing[i...])
        result.append(contentsOf: added[j...])
        return result
    }

    private static func compare(_ a: EventRow, _ b: EventRow,
                                _ order: [KeyPathComparator<EventRow>]) -> ComparisonResult {
        for comparator in order {
            let result = comparator.compare(a, b)
            if result != .orderedSame { return result }
        }
        return .orderedSame
    }
}

// Alarm summary

extension MainViewModel {
    /// Active alarms of this connection nobody acknowledged yet (badge for
    /// the Events tab, the connection list and the Dock).
    var unacknowledgedAlarmCount: Int {
        EventAlarmSummary.unacknowledgedCount(in: subscriptionViewModel.conditionStates.values)
    }
}

enum EventAlarmSummary {
    /// Retained conditions with AckedState false; active or not, because an
    /// inactive unacknowledged alarm still needs the operator.
    static func unacknowledgedCount(in conditions: some Sequence<OPCUAEvent>) -> Int {
        conditions.reduce(0) { count, event in
            count + (event.isAcknowledged == false && event.retain != false ? 1 : 0)
        }
    }
}
