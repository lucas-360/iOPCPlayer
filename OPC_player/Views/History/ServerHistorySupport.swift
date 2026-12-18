//
//  ServerHistorySupport.swift
//  OPC_player
//
//  Rules of the Server History pane without UI: event order, aggregate
//  intervals, chart samples and the CSV / JSON export
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import SwiftUI

/// Processing interval of an aggregated read (HistoryReadProcessed).
enum ServerHistoryInterval: String, CaseIterable, Identifiable {
    case automatic, second1, seconds10, minute1, minutes5, minutes15, hour1, day1, wholeRange
    var id: Self { self }

    var label: LocalizedStringKey {
        switch self {
        case .automatic: return "Automatic"
        case .second1: return "1 Second"
        case .seconds10: return "10 Seconds"
        case .minute1: return "1 Minute"
        case .minutes5: return "5 Minutes"
        case .minutes15: return "15 Minutes"
        case .hour1: return "1 Hour"
        case .day1: return "1 Day"
        case .wholeRange: return "Whole Range"
        }
    }

    /// Seconds per interval for a range of `span` seconds; 0 = one value
    /// for the whole range (the service's convention).
    func seconds(forSpan span: TimeInterval) -> TimeInterval {
        switch self {
        case .automatic: return ServerHistoryFormat.automaticInterval(for: span)
        case .second1: return 1
        case .seconds10: return 10
        case .minute1: return 60
        case .minutes5: return 300
        case .minutes15: return 900
        case .hour1: return 3600
        case .day1: return 86_400
        case .wholeRange: return 0
        }
    }
}

/// What the export describes besides the rows.
struct ServerHistoryExportContext {
    var nodeId: String
    var displayName: String?
    var server: String
    var endpointUrl: String?
    /// "raw", "processed" or "events".
    var mode: String
    var aggregate: String?
    /// Seconds; nil for raw values and events, 0 = whole range.
    var processingInterval: TimeInterval?
    var start: Date
    var end: Date
}

/// Pure helpers of the Server History pane (unit tested).
enum ServerHistoryFormat {
    /// Shown instead of a time for events the server sent without a Time field.
    static var noTimeText: String { String(localized: "(no time)") }

    /// Points per chart; MonitorTrendBuffer.downsample keeps min and max per bucket.
    static let chartPointBudget = 1_500

    /// Intervals an automatic aggregate aims at for a range.
    static let automaticIntervalTarget = 300.0

    private static let niceIntervals: [TimeInterval] = [
        1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10_800, 21_600, 43_200, 86_400,
    ]

    /// About `automaticIntervalTarget` intervals, snapped to a round
    /// length (1 s … 1 day, a whole number of days beyond).
    static func automaticInterval(for span: TimeInterval) -> TimeInterval {
        guard span.isFinite, span > 0 else { return 1 }
        let raw = span / automaticIntervalTarget
        if let nice = niceIntervals.first(where: { $0 >= raw }) { return nice }
        return (raw / 86_400).rounded(.up) * 86_400
    }

    /// Number of values an aggregated read of `span` returns (1 for the
    /// whole range).
    static func intervalCount(span: TimeInterval, interval: TimeInterval) -> Int {
        guard span.isFinite, span > 0, interval.isFinite, interval > 0 else { return 1 }
        let count = (span / interval).rounded(.up)
        return count >= Double(Int.max) ? Int.max : max(1, Int(count))
    }

    // Events

    /// Events in time order (descending for a reverse read); those without
    /// a Time field come last, in the order the server sent them.
    static func sortedEvents(_ events: [OPCUAEvent], ascending: Bool = true) -> [OPCUAEvent] {
        let timed = events.enumerated().filter { $0.element.hasTimestamp }
        let untimed = events.filter { !$0.hasTimestamp }
        // Offsets keep equal times in arrival order (sorted(by:) is not stable).
        let ordered = timed.sorted { lhs, rhs in
            if lhs.element.timestamp != rhs.element.timestamp {
                return ascending ? lhs.element.timestamp < rhs.element.timestamp
                                 : lhs.element.timestamp > rhs.element.timestamp
            }
            return lhs.offset < rhs.offset
        }
        return ordered.map(\.element) + untimed
    }

    /// The events with a time, in the (sorted) list's order: where "Load
    /// More" continues.
    static func timedPrefix(_ sorted: [OPCUAEvent]) -> [OPCUAEvent] {
        Array(sorted.prefix { $0.hasTimestamp })
    }

    /// A follow-up read returns the timeless events again; those with an
    /// EventId already loaded are dropped.
    static func droppingKnownUntimed(_ batch: [OPCUAEvent], loaded: [OPCUAEvent]) -> [OPCUAEvent] {
        let known = Set(loaded.lazy.filter { !$0.hasTimestamp }.compactMap(\.eventId))
        guard !known.isEmpty else { return batch }
        return batch.filter { event in
            guard !event.hasTimestamp, let id = event.eventId else { return true }
            return !known.contains(id)
        }
    }

    static func eventTimeText(_ event: OPCUAEvent, format: (Date) -> String) -> String {
        event.hasTimestamp ? format(event.timestamp) : noTimeText
    }

    // Chart

    /// Numeric, not Bad values with a time, in time order (a reverse read
    /// arrives newest first). Booleans count as 0 / 1.
    static func chartSamples(_ values: [OPCUADataValue]) -> [MonitorSample] {
        values.compactMap { value -> MonitorSample? in
            guard !value.status.isBad, let time = DataHistoryView.historyTime(value),
                  let number = value.value.typedValue.numericValue, number.isFinite else { return nil }
            return MonitorSample(time: time, value: number)
        }
        .sorted { $0.time < $1.time }
    }

    // Export

    /// Locale-neutral value text for files and the clipboard (ISO 8601 dates).
    static func persistText(_ value: OPCUADataValue) -> String {
        let registry = CustomTypeRegistry.shared
        return value.value.typedValue.persistDescription { registry.describe($0) }
    }

    static func statusHex(_ status: OPCUAStatusCode) -> String {
        String(format: "0x%08X", status.code)
    }

    private static func localTimeFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }

    static func valuesCSV(_ values: [OPCUADataValue], context: ServerHistoryExportContext) -> String {
        let local = localTimeFormatter()
        var text = "source_timestamp_utc,source_local_time,server_timestamp_utc,value,status,status_name,status_text,node_id,server"
        if context.aggregate != nil { text += ",aggregate,processing_interval_s" }
        text += "\n"
        let interval = context.processingInterval.map { $0.formatted(.number.locale(Locale(identifier: "en_US_POSIX")).grouping(.never)) } ?? ""
        for value in values {
            var fields = [value.sourceTimestamp.map(HistoryTimestamp.string(from:)) ?? "",
                          value.sourceTimestamp.map(local.string(from:)) ?? "",
                          value.serverTimestamp.map(HistoryTimestamp.string(from:)) ?? "",
                          persistText(value),
                          statusHex(value.status), value.status.name, value.status.explained,
                          context.nodeId, context.server]
            if let aggregate = context.aggregate { fields += [aggregate, interval] }
            text += fields.map { SessionExportWriter.csvField($0, guardFormulas: true) }.joined(separator: ",") + "\n"
        }
        return text
    }

    static func eventsCSV(_ events: [OPCUAEvent], context: ServerHistoryExportContext) -> String {
        let local = localTimeFormatter()
        var text = "time_utc,local_time,severity,event_type,source_node,source_name,message,event_id,node_id,server\n"
        for event in events {
            let fields = [event.hasTimestamp ? HistoryTimestamp.string(from: event.timestamp) : "",
                          event.hasTimestamp ? local.string(from: event.timestamp) : "",
                          "\(event.severity)", event.eventType, event.sourceNode.toString(),
                          event.sourceName ?? "", event.message,
                          event.eventId.map(hex) ?? "", context.nodeId, context.server]
            text += fields.map { SessionExportWriter.csvField($0, guardFormulas: true) }.joined(separator: ",") + "\n"
        }
        return text
    }

    static func valuesJSON(_ values: [OPCUADataValue], context: ServerHistoryExportContext) throws -> Data {
        let rows: [[String: Any]] = values.map { value in
            ["sourceTimestamp": value.sourceTimestamp.map(HistoryTimestamp.string(from:)) ?? NSNull(),
             "serverTimestamp": value.serverTimestamp.map(HistoryTimestamp.string(from:)) ?? NSNull(),
             "value": persistText(value),
             "status": statusHex(value.status),
             "statusName": value.status.name,
             "statusText": value.status.explained]
        }
        return try json(header(context), key: "values", rows: rows)
    }

    static func eventsJSON(_ events: [OPCUAEvent], context: ServerHistoryExportContext) throws -> Data {
        let rows: [[String: Any]] = events.map { event in
            ["time": event.hasTimestamp ? HistoryTimestamp.string(from: event.timestamp) : NSNull(),
             "severity": Int(event.severity),
             "eventType": event.eventType,
             "sourceNode": event.sourceNode.toString(),
             "sourceName": event.sourceName ?? NSNull(),
             "message": event.message,
             "eventId": event.eventId.map(hex) ?? NSNull()]
        }
        return try json(header(context), key: "events", rows: rows)
    }

    private static func header(_ context: ServerHistoryExportContext) -> [String: Any] {
        var header: [String: Any] = [
            "nodeId": context.nodeId,
            "server": context.server,
            "mode": context.mode,
            "start": HistoryTimestamp.string(from: context.start),
            "end": HistoryTimestamp.string(from: context.end),
            "exportedAt": HistoryTimestamp.string(from: Date()),
        ]
        if let name = context.displayName { header["displayName"] = name }
        if let url = context.endpointUrl { header["endpointUrl"] = url }
        if let aggregate = context.aggregate { header["aggregate"] = aggregate }
        if let interval = context.processingInterval { header["processingIntervalSeconds"] = interval }
        return header
    }

    private static func json(_ header: [String: Any], key: String, rows: [[String: Any]]) throws -> Data {
        var object = header
        object[key] = rows
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

/// A history chart's curve, computed once per change of the values: sorting
/// and downsampling up to 100,000 values must not run on every redraw of the
/// pane (each keystroke in the form re-evaluates its body).
struct HistoryChartData: Equatable {
    /// Downsampled to `ServerHistoryFormat.chartPointBudget`.
    let points: [MonitorSample]
    /// Statistics over all samples, not the downsampled ones.
    let stats: MonitorTrendBuffer.Stats?
    let start: Date
    /// Time of the newest sample.
    let last: Date
    /// After `start` even for a single sample (the chart needs a span).
    var end: Date { last > start ? last : start.addingTimeInterval(1) }

    /// Nil when there are fewer than `minimumCount` samples. `samples` must
    /// be in time order (as `chartSamples` returns them).
    init?(samples: [MonitorSample], minimumCount: Int = 2) {
        guard samples.count >= max(1, minimumCount),
              let first = samples.first?.time, let last = samples.last?.time else { return nil }
        points = MonitorTrendBuffer.downsample(samples[...], maxPoints: ServerHistoryFormat.chartPointBudget)
        stats = MonitorTrendBuffer.stats(of: samples)
        start = first
        self.last = last
    }

    init?(values: [OPCUADataValue]) {
        self.init(samples: ServerHistoryFormat.chartSamples(values))
    }
}

/// How the history tables show a value: floating-point numbers with the
/// user's decimal separator and at most ten significant digits, DateTime
/// values in local time. Everything else, and anything that doesn't parse,
/// is shown as stored. Exports, copies and tooltips keep the raw text.
enum HistoryValueText {
    /// A value recorded as text, with its OPC UA data type name.
    static func display(_ raw: String, dataType: String?, locale: Locale = .current,
                        timeZone: TimeZone = .current) -> String {
        switch dataType {
        case "Double", "Float":
            guard let value = Double(raw.trimmingCharacters(in: .whitespaces)) else { return raw }
            return number(value, significantDigits: 10, locale: locale) ?? raw
        case "DateTime":
            guard let date = HistoryTimestamp.date(from: raw) else { return raw }
            return time(date, locale: locale, timeZone: timeZone)
        default:
            return raw
        }
    }

    /// A value read from the server.
    static func display(_ value: VariantValue, locale: Locale = .current) -> String {
        switch value {
        // A Float has about seven significant digits; more would show the
        // binary rounding (23.017 as 23.0170002).
        case .float(let v): number(Double(v), significantDigits: 7, locale: locale) ?? value.description
        case .double(let v): number(v, significantDigits: 10, locale: locale) ?? value.description
        default: value.description
        }
    }

    /// Nil for values a plain decimal can't show well (infinity, NaN, very
    /// large or very small magnitudes), which keep their stored form.
    private static func number(_ value: Double, significantDigits: Int, locale: Locale) -> String? {
        guard value.isFinite else { return nil }
        let magnitude = abs(value)
        guard magnitude == 0 || (magnitude >= 1e-6 && magnitude < 1e15) else { return nil }
        return value.formatted(.number.locale(locale).grouping(.never)
            .precision(.significantDigits(1...significantDigits)))
    }

    private static func time(_ date: Date, locale: Locale, timeZone: TimeZone) -> String {
        var style = Date.FormatStyle.dateTime.year().month(.abbreviated).day()
            .hour().minute().second().secondFraction(.fractional(3))
        style.locale = locale
        style.timeZone = timeZone
        return date.formatted(style)
    }
}
