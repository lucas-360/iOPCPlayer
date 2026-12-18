//
//  WorkspaceItemList.swift
//  OPC_player
//
//  Plain monitored-item lists (CSV or JSON with NodeIds) for the Data
//  Monitor: import, export and drag & drop of such files
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import UniformTypeIdentifiers

/// One row of an item list. Only the NodeId is required; missing settings
/// fall back to the Monitored Item Defaults.
nonisolated struct WorkspaceItemListEntry: Codable, Sendable, Equatable {
    var nodeId: String
    var displayName: String?
    var samplingInterval: Double?
    var queueSize: UInt32?
    var discardOldest: Bool?
    var trigger: OPCUADataChangeTrigger?
    var deadbandType: OPCUADeadbandType?
    var deadbandValue: Double?
    var monitoringMode: WorkspaceItem.MonitoringMode?

    init(nodeId: String, displayName: String? = nil, samplingInterval: Double? = nil, queueSize: UInt32? = nil,
         discardOldest: Bool? = nil, trigger: OPCUADataChangeTrigger? = nil, deadbandType: OPCUADeadbandType? = nil,
         deadbandValue: Double? = nil, monitoringMode: WorkspaceItem.MonitoringMode? = nil) {
        self.nodeId = nodeId
        self.displayName = displayName
        self.samplingInterval = samplingInterval
        self.queueSize = queueSize
        self.discardOldest = discardOldest
        self.trigger = trigger
        self.deadbandType = deadbandType
        self.deadbandValue = deadbandValue
        self.monitoringMode = monitoringMode
    }

    init(_ item: WorkspaceItem) {
        self.init(nodeId: item.nodeId, displayName: item.displayName, samplingInterval: item.samplingInterval,
                  queueSize: item.queueSize, discardOldest: item.discardOldest, trigger: item.filter.trigger,
                  deadbandType: item.filter.deadbandType, deadbandValue: item.filter.deadbandValue,
                  monitoringMode: item.monitoringMode)
    }

    /// The entry as a workspace item, defaults filled in.
    func item(defaultSampling: Double, defaultQueue: UInt32) -> WorkspaceItem {
        var filter = OPCUADataChangeFilter.default
        if let trigger { filter.trigger = trigger }
        if let deadbandType { filter.deadbandType = deadbandType }
        if let deadbandValue, deadbandValue.isFinite, deadbandValue >= 0 { filter.deadbandValue = deadbandValue }
        return WorkspaceItem(nodeId: nodeId, displayName: displayName ?? "",
                             samplingInterval: samplingInterval.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? defaultSampling,
                             queueSize: queueSize.flatMap { $0 > 0 ? $0 : nil } ?? defaultQueue,
                             discardOldest: discardOldest ?? true, filter: filter,
                             monitoringMode: monitoringMode ?? .reporting)
    }
}

/// Why an item list file could not be used.
nonisolated enum WorkspaceItemListError: Error, LocalizedError, Equatable {
    case empty
    case tooLarge(Int)
    case unreadable

    var errorDescription: String? {
        switch self {
        case .empty: return String(localized: "The file contains no NodeIds.")
        case .tooLarge(let limit): return String(localized: "The file has more than \(limit) items.")
        case .unreadable: return String(localized: "The file is neither a CSV nor a JSON item list.")
        }
    }
}

/// Parsing and writing of item lists.
nonisolated enum WorkspaceItemList {
    /// More is refused (a monitor with this many items is unusable anyway).
    static let maxEntries = 10_000
    /// Larger files are not read at all.
    static let maxFileSize = 16 << 20

    static let csvColumns = ["NodeId", "DisplayName", "SamplingInterval", "QueueSize", "DiscardOldest",
                             "Trigger", "DeadbandType", "DeadbandValue", "MonitoringMode"]

    /// Types accepted by import and drag & drop.
    static var contentTypes: [UTType] { [.commaSeparatedText, .tabSeparatedText, .json, .plainText, WorkspaceFormat.contentType] }

    struct ParseResult: Sendable, Equatable {
        var entries: [WorkspaceItemListEntry]
        /// Rows that were skipped, with their line number.
        var problems: [String]
    }

    // Reading

    /// JSON (array of objects or strings, `{ "items": [...] }` or a whole
    /// workspace file) or CSV/TSV with or without a header row.
    static func parse(_ data: Data) throws(WorkspaceItemListError) -> ParseResult {
        guard data.count <= maxFileSize else { throw .tooLarge(maxEntries) }
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        guard let text = String(data: bytes, encoding: .utf8) ?? String(data: bytes, encoding: .isoLatin1) else {
            throw .unreadable
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw .empty }
        let result: ParseResult
        if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") {
            guard let json = parseJSON(Data(trimmed.utf8)) else { throw .unreadable }
            result = json
        } else {
            result = parseCSV(text)
        }
        guard result.entries.count <= maxEntries else { throw .tooLarge(maxEntries) }
        guard !result.entries.isEmpty else { throw .empty }
        return result
    }

    static func parseJSON(_ data: Data) -> ParseResult? {
        let decoder = WorkspaceDocument.makeDecoder()
        if let document = try? WorkspaceDocument.decode(data) {
            let entries = document.servers.flatMap { $0.subscriptions.flatMap(\.items) }.map(WorkspaceItemListEntry.init)
            return ParseResult(entries: entries, problems: [])
        }
        if let entries = try? decoder.decode([WorkspaceItemListEntry].self, from: data) {
            return ParseResult(entries: entries.filter { !$0.nodeId.isEmpty }, problems: [])
        }
        if let ids = try? decoder.decode([String].self, from: data) {
            return ParseResult(entries: ids.map { WorkspaceItemListEntry(nodeId: $0) }.filter { !$0.nodeId.isEmpty },
                               problems: [])
        }
        struct Wrapper: Decodable { var items: [WorkspaceItemListEntry] }
        if let wrapper = try? decoder.decode(Wrapper.self, from: data) {
            return ParseResult(entries: wrapper.items.filter { !$0.nodeId.isEmpty }, problems: [])
        }
        return nil
    }

    /// CSV with `,`, `;` or tab (detected on the first line), RFC 4180
    /// quoting, `#` comment lines. Cells are only ever read as text; the
    /// apostrophe an export put before formula characters is removed.
    static func parseCSV(_ text: String) -> ParseResult {
        let rows = csvRows(text)
        guard let first = rows.first(where: { !$0.cells.allSatisfy(\.isEmpty) }) else {
            return ParseResult(entries: [], problems: [])
        }
        let separator = detectSeparator(text)
        var columns: [String: Int] = ["nodeid": 0, "displayname": 1]
        var dataRows = rows
        let header = first.cells.map { normalizedHeader($0) }
        if header.contains("nodeid") {
            columns = [:]
            for (index, name) in header.enumerated() where columns[name] == nil { columns[name] = index }
            dataRows.removeAll { $0.line <= first.line }
        }
        var result = ParseResult(entries: [], problems: [])
        for row in dataRows {
            let cells = row.cells
            if cells.allSatisfy(\.isEmpty) { continue }
            if let firstCell = cells.first, firstCell.hasPrefix("#") { continue }
            func cell(_ name: String) -> String? {
                guard let index = columns[name], index < cells.count else { return nil }
                let value = unguarded(cells[index].trimmingCharacters(in: .whitespaces))
                return value.isEmpty ? nil : value
            }
            guard let nodeId = cell("nodeid") else {
                result.problems.append(String(localized: "Line \(row.line): no NodeId"))
                continue
            }
            // One more than allowed is enough to refuse the file.
            if result.entries.count > maxEntries { break }
            result.entries.append(WorkspaceItemListEntry(
                nodeId: nodeId,
                displayName: cell("displayname") ?? cell("name"),
                samplingInterval: cell("samplinginterval").flatMap { number($0, separator: separator) },
                queueSize: cell("queuesize").flatMap { UInt32($0) },
                discardOldest: cell("discardoldest").flatMap(bool),
                trigger: cell("trigger").flatMap(trigger),
                deadbandType: cell("deadbandtype").flatMap(deadbandType),
                deadbandValue: cell("deadbandvalue").flatMap { number($0, separator: separator) },
                monitoringMode: cell("monitoringmode").flatMap(mode)))
        }
        return result
    }

    private struct Row {
        var line: Int
        var cells: [String]
    }

    /// Splits into rows and cells; quoted cells may contain separators,
    /// quotes ("") and line breaks.
    private static func csvRows(_ text: String) -> [Row] {
        let separator = detectSeparator(text)
        var rows: [Row] = []
        var cells: [String] = []
        var cell = ""
        var quoted = false
        var line = 1
        var rowLine = 1
        var iterator = text.makeIterator()
        var pending: Character?
        while let character = pending ?? iterator.next() {
            pending = nil
            if quoted {
                if character == "\"" {
                    if let next = iterator.next() {
                        if next == "\"" { cell.append("\"") } else { quoted = false; pending = next }
                    } else {
                        quoted = false
                    }
                } else {
                    if character.isNewline { line += 1 }
                    cell.append(character)
                }
                continue
            }
            if character == "\"" && cell.isEmpty {
                quoted = true
            } else if character == separator, !(separator == ";" && isNodeIdPrefix(cell)) {
                cells.append(cell)
                cell = ""
            } else if character.isNewline {
                cells.append(cell)
                rows.append(Row(line: rowLine, cells: cells))
                cells = []
                cell = ""
                line += 1
                rowLine = line
            } else {
                cell.append(character)
            }
        }
        if !cell.isEmpty || !cells.isEmpty {
            cells.append(cell)
            rows.append(Row(line: rowLine, cells: cells))
        }
        return rows
    }

    /// The separator that occurs most often outside quotes on the first line.
    static func detectSeparator(_ text: String) -> Character {
        var counts: [Character: Int] = [",": 0, ";": 0, "\t": 0]
        var quoted = false
        var cell = ""
        for character in text {
            if character == "\"" { quoted.toggle() }
            if !quoted, character.isNewline { break }
            // The ";" of "ns=2;s=…" belongs to the NodeId.
            if !quoted, counts[character] != nil, !(character == ";" && isNodeIdPrefix(cell)) {
                counts[character, default: 0] += 1
                cell = ""
            } else {
                cell.append(character)
            }
        }
        // A plain NodeId list has none of them: one column, "," is as good as any.
        var best: Character = ","
        for candidate: Character in [";", "\t"] where counts[candidate, default: 0] > counts[best, default: 0] {
            best = candidate
        }
        return best
    }

    /// `ns=2`, `nsu=urn:x`, `svr=0;ns=2`: the text before a NodeId's own ";".
    static func isNodeIdPrefix(_ cell: String) -> Bool {
        var rest = Substring(cell.trimmingCharacters(in: .whitespaces))
        if rest.hasPrefix("svr="), let semi = rest.firstIndex(of: ";") {
            guard rest[rest.index(rest.startIndex, offsetBy: 4)..<semi].allSatisfy(\.isNumber) else { return false }
            rest = rest[rest.index(after: semi)...]
        } else if rest.hasPrefix("svr=") {
            return rest.dropFirst(4).allSatisfy(\.isNumber) && rest.count > 4
        }
        if rest.hasPrefix("nsu=") { return !rest.contains(";") }
        if rest.hasPrefix("ns=") {
            let digits = rest.dropFirst(3)
            return !digits.isEmpty && digits.allSatisfy(\.isNumber)
        }
        return false
    }

    private static func normalizedHeader(_ text: String) -> String {
        unguarded(text).lowercased().filter { $0.isLetter }
    }

    /// Removes the apostrophe an export puts before `= + - @`.
    static func unguarded(_ text: String) -> String {
        guard text.hasPrefix("'"), let second = text.dropFirst().first, "=+-@\t\r".contains(second) else { return text }
        return String(text.dropFirst())
    }

    private static func number(_ text: String, separator: Character) -> Double? {
        let normalized = separator == "," ? text : text.replacingOccurrences(of: ",", with: ".")
        return Double(normalized).flatMap { $0.isFinite ? $0 : nil }
    }

    private static func bool(_ text: String) -> Bool? {
        switch text.lowercased() {
        case "true", "yes", "1": return true
        case "false", "no", "0": return false
        default: return nil
        }
    }

    private static func trigger(_ text: String) -> OPCUADataChangeTrigger? {
        if let raw = Int(text) { return OPCUADataChangeTrigger(rawValue: raw) }
        switch text.lowercased().filter({ $0.isLetter }) {
        case "status": return .status
        case "statusvalue": return .statusValue
        case "statusvaluetimestamp": return .statusValueTimestamp
        default: return nil
        }
    }

    private static func deadbandType(_ text: String) -> OPCUADeadbandType? {
        if let raw = Int(text) { return OPCUADeadbandType(rawValue: raw) }
        switch text.lowercased() {
        case "none": return OPCUADeadbandType.none
        case "absolute": return .absolute
        case "percent": return .percent
        default: return nil
        }
    }

    private static func mode(_ text: String) -> WorkspaceItem.MonitoringMode? {
        WorkspaceItem.MonitoringMode(rawValue: text.lowercased())
    }

    // Writing

    /// CSV with header; text cells a spreadsheet would run as a formula get
    /// an apostrophe (display names come from the server).
    static func csv(_ entries: [WorkspaceItemListEntry]) -> String {
        var lines = [csvColumns.joined(separator: ",")]
        lines.reserveCapacity(entries.count + 1)
        for entry in entries {
            let cells: [String] = [
                entry.nodeId,
                entry.displayName ?? "",
                entry.samplingInterval.map { format($0) } ?? "",
                entry.queueSize.map(String.init) ?? "",
                entry.discardOldest.map { $0 ? "true" : "false" } ?? "",
                entry.trigger.map(triggerName) ?? "",
                entry.deadbandType.map(deadbandName) ?? "",
                entry.deadbandValue.map { format($0) } ?? "",
                entry.monitoringMode?.rawValue ?? "",
            ]
            lines.append(cells.map { SessionExportWriter.csvField($0, guardFormulas: true) }.joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    static func json(_ entries: [WorkspaceItemListEntry]) throws -> Data {
        try WorkspaceDocument.makeEncoder().encode(entries)
    }

    private static func format(_ value: Double) -> String {
        value.rounded() == value && abs(value) < 1e15 ? String(Int64(value)) : String(value)
    }

    private static func triggerName(_ trigger: OPCUADataChangeTrigger) -> String {
        switch trigger {
        case .status: return "Status"
        case .statusValue: return "StatusValue"
        case .statusValueTimestamp: return "StatusValueTimestamp"
        }
    }

    private static func deadbandName(_ type: OPCUADeadbandType) -> String {
        switch type {
        case .none: return "None"
        case .absolute: return "Absolute"
        case .percent: return "Percent"
        }
    }
}
