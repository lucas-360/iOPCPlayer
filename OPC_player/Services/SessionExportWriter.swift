//
//  SessionExportWriter.swift
//  OPC_player
//
//  Encodes a session timeline as CSV or JSON piece by piece, so exports are
//  streamed to disk page by page instead of being built in memory.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

nonisolated enum SessionExportFormat: String, CaseIterable, Sendable {
    case csv, json
}

nonisolated struct SessionExportWriter {
    let format: SessionExportFormat
    /// Semicolon separator, UTF-8 BOM, CRLF and protection against formula
    /// injection, so German Excel opens the file directly.
    let excelCompatible: Bool

    private let separator: Character
    private let newline: String
    private let localFormatter: DateFormatter

    init(format: SessionExportFormat, excelCompatible: Bool = false) {
        self.format = format
        self.excelCompatible = excelCompatible && format == .csv
        separator = self.excelCompatible ? ";" : ","
        newline = self.excelCompatible ? "\r\n" : "\n"
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        localFormatter = formatter
    }

    /// timestamp_utc/local_time: when the client received or logged the
    /// entry; source_time_utc: the time the server delivered (data changes,
    /// events).
    static let csvColumns = ["timestamp_utc", "local_time", "kind", "node_id", "title", "value",
                             "status", "status_hex", "extra", "source_time_utc"]

    func header(session: StoredSession?, exportedAt: Date = Date()) -> Data {
        switch format {
        case .csv:
            var text = excelCompatible ? "\u{FEFF}" : ""
            if let session {
                for (key, value) in Self.metadata(of: session, exportedAt: exportedAt) {
                    // Comment lines; most CSV readers skip them (pandas: comment="#").
                    let flat = value.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
                    text += "# \(key): \(flat)\(newline)"
                }
            }
            text += Self.csvColumns.joined(separator: String(separator)) + newline
            return Data(text.utf8)
        case .json:
            var object: [String: Any] = [:]
            if let session {
                for (key, value) in Self.metadata(of: session, exportedAt: exportedAt) { object[key] = value }
                object["counts"] = ["dataChanges": session.dataChangeCount, "events": session.eventCount,
                                    "methodCalls": session.methodCallCount, "writes": session.writeCount,
                                    "logEntries": session.logCount]
            }
            let sessionJSON = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            return Data("{\"session\":\(sessionJSON),\"entries\":[".utf8)
        }
    }

    func row(_ entry: SessionEntry, isFirst: Bool) -> Data {
        let utc = HistoryTimestamp.string(from: entry.timestamp)
        let local = localFormatter.string(from: entry.timestamp)
        let statusHex = Self.statusHex(entry)
        let source = entry.sourceTimestamp.map(HistoryTimestamp.string(from:)) ?? ""
        switch format {
        case .csv:
            let fields = [utc, local, entry.kind.rawValue, entry.nodeId, entry.title, entry.value,
                          entry.status, statusHex, entry.extra, source]
            let line = fields.map { Self.csvField($0, separator: separator, guardFormulas: excelCompatible) }
                .joined(separator: String(separator))
            return Data((line + newline).utf8)
        case .json:
            var object: [String: String] = [
                "timestamp": utc, "kind": entry.kind.rawValue, "nodeId": entry.nodeId, "title": entry.title,
                "value": entry.value, "status": entry.status, "statusHex": statusHex, "extra": entry.extra
            ]
            if !source.isEmpty { object["sourceTimestamp"] = source }
            let json = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            return Data(((isFirst ? "\n" : ",\n") + json).utf8)
        }
    }

    func footer() -> Data {
        format == .json ? Data("\n]}\n".utf8) : Data()
    }

    /// Quotes fields containing the separator, quotes or line breaks. With
    /// `guardFormulas`, text a spreadsheet would run as a formula (values come
    /// from the server) is prefixed with an apostrophe.
    static func csvField(_ value: String, separator: Character = ",", guardFormulas: Bool = false) -> String {
        var text = value
        if guardFormulas, let first = text.first, "=+-@\t\r".contains(first),
           Double(text) == nil {
            text = "'" + text
        }
        let needsQuotes = text.contains { $0 == separator || $0 == "\"" || $0 == "\n" || $0 == "\r" }
        return needsQuotes ? "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : text
    }

    /// Data changes store the numeric status code; shown as 0x… for lookups.
    static func statusHex(_ entry: SessionEntry) -> String {
        guard entry.kind == .dataChange, let code = UInt32(entry.status) else { return "" }
        return String(format: "0x%08X", code)
    }

    private static func metadata(of session: StoredSession, exportedAt: Date) -> [(String, String)] {
        var items: [(String, String)] = [
            ("format", "iOPCPlayer session export"),
            ("sessionId", String(session.id)),
            ("endpointUrl", session.endpointUrl),
            ("startedAt", HistoryTimestamp.string(from: session.startedAt))
        ]
        if let name = session.name, !name.isEmpty { items.append(("name", name)) }
        if let ended = session.endedAt { items.append(("endedAt", HistoryTimestamp.string(from: ended))) }
        if session.wasInterrupted { items.append(("interrupted", "true")) }
        if let notes = session.notes, !notes.isEmpty { items.append(("notes", notes)) }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        items.append(("appVersion", version))
        items.append(("exportedAt", HistoryTimestamp.string(from: exportedAt)))
        return items
    }
}
