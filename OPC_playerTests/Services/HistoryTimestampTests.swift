//
//  HistoryTimestampTests.swift
//  OPC_playerTests
//
//  Millisecond timestamps, deterministic ordering, the v2 -> v3 migration,
//  timeline search/paging and the streamed export of the history database.
//  Every test uses its own temporary database.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
import SQLite3
@testable import OPC_player

final class HistoryTimestampTests: XCTestCase {

    private func makeFolder() -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "OPC_playerTests-TS-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func makeDatabase(in folder: URL? = nil) -> DatabaseManager {
        let folder = folder ?? makeFolder()
        let db = DatabaseManager(databaseURL: folder.appending(path: "test.sqlite"))
        addTeardownBlock { await db.close() }
        return db
    }

    private func withRawDatabase(at url: URL, _ body: (OpaquePointer?) -> Void) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path(percentEncoded: false), &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        body(db)
    }

    private func exec(_ db: OpaquePointer?, _ sql: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)),
                       file: file, line: line)
    }

    private func texts(_ db: OpaquePointer?, _ sql: String) -> [String] {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        var result: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            result.append(sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "")
        }
        return result
    }

    // HistoryTimestamp

    func test_timestamp_formatsFixedWidthWithMilliseconds() {
        let date = Date(timeIntervalSince1970: 1_700_000_000.123)
        let text = HistoryTimestamp.string(from: date)
        XCTAssertEqual(text, "2023-11-14T22:13:20.123Z")
        XCTAssertEqual(text.count, 24)
        let parsed = try? XCTUnwrap(HistoryTimestamp.date(from: text))
        XCTAssertEqual(parsed?.timeIntervalSince1970 ?? 0, 1_700_000_000.123, accuracy: 0.0005)
    }

    func test_timestamp_parsesLegacyAndSQLiteForms() throws {
        let legacy = try XCTUnwrap(HistoryTimestamp.date(from: "2024-01-15T12:00:00Z"))
        XCTAssertEqual(legacy.timeIntervalSince1970, 1_705_320_000, accuracy: 0.001)
        let sqlite = try XCTUnwrap(HistoryTimestamp.date(from: "2024-01-15 12:00:00"))
        XCTAssertEqual(sqlite, legacy)
        let offset = try XCTUnwrap(HistoryTimestamp.date(from: "2024-01-15T13:00:00.500+01:00"))
        XCTAssertEqual(offset.timeIntervalSince1970, 1_705_320_000.5, accuracy: 0.001)
        XCTAssertNil(HistoryTimestamp.date(from: "not a date"))
        XCTAssertNil(HistoryTimestamp.date(from: "2024-13-15T12:00:00Z"))
        XCTAssertEqual(HistoryTimestamp.sqliteString(from: legacy), "2024-01-15 12:00:00")
    }

    func test_timestamp_beforeEpochAndOrdering() throws {
        let early = Date(timeIntervalSince1970: -0.25)
        XCTAssertEqual(HistoryTimestamp.string(from: early), "1969-12-31T23:59:59.750Z")
        let opcEpoch = try XCTUnwrap(HistoryTimestamp.date(from: "1601-01-01T00:00:00.000Z"))
        XCTAssertEqual(HistoryTimestamp.string(from: opcEpoch), "1601-01-01T00:00:00.000Z")
        // Fixed width: string order equals time order.
        let dates = (0..<50).map { Date(timeIntervalSince1970: 1_700_000_000 + Double($0) * 0.037) }
        let strings = dates.map(HistoryTimestamp.string(from:))
        XCTAssertEqual(strings, strings.sorted())
    }

    // Storage precision and ordering

    func test_dataChanges_keepMillisecondsAndSortNewestFirst() async {
        let db = makeDatabase()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for step in 0..<3 {
            await db.saveDataChangeSync(timestamp: base.addingTimeInterval(Double(step) * 0.1), nodeId: "ns=2;s=Fast",
                                        displayName: "Fast", valueDescription: "\(step)", dataType: "Int32", statusCode: 0)
        }
        let rows = await db.getDataHistory(forNodeId: "ns=2;s=Fast", limit: 10)
        XCTAssertEqual(rows.map(\.value), ["2", "1", "0"])
        XCTAssertEqual(rows.map(\.timestamp), ["2023-11-14T22:13:20.200Z", "2023-11-14T22:13:20.100Z", "2023-11-14T22:13:20.000Z"])
    }

    func test_equalTimestamps_sortByIdDeterministically() async throws {
        let db = makeDatabase()
        let sessionId = try await startedSession(db, "opc.tcp://plc:4840")
        let time = Date(timeIntervalSince1970: 1_700_000_000.5)
        for index in 0..<5 {
            await db.saveDataChangeSync(timestamp: time, nodeId: "ns=2;s=A", displayName: "A",
                                        valueDescription: "\(index)", dataType: "Int32", statusCode: 0, session: sessionId)
        }
        let first = await db.getSessionEntries(sessionId)
        let second = await db.getSessionEntries(sessionId)
        XCTAssertEqual(first.map(\.value), ["4", "3", "2", "1", "0"])
        XCTAssertEqual(first.map(\.id), second.map(\.id))
        await db.endSession(sessionId)
    }

    // Receive order

    func test_futureServerClock_doesNotPinRowsToTheTop() async throws {
        let db = makeDatabase()
        let sessionId = try await startedSession(db, "opc.tcp://plc:4840")
        // A PLC whose clock runs a year ahead, then a correct one.
        let future = Date().addingTimeInterval(365 * 86_400)
        await db.saveDataChangeRows([StoredDataChangeRow(timestamp: future, nodeId: "ns=2;s=A", displayName: "A",
                                                         value: "ahead", dataType: "Int32", statusCode: 0,
                                                         sourceTimestamp: future, serverTimestamp: future)],
                                    session: sessionId)
        await db.saveEventRows([StoredEventRow(timestamp: future, sourceNodeId: "i=2253", eventType: "Alarm",
                                               message: "ahead", severity: 500, fieldsJson: "{}")], session: sessionId)
        try await Task.sleep(for: .milliseconds(5))
        let now = Date()
        await db.saveDataChangeRows([StoredDataChangeRow(timestamp: now, nodeId: "ns=2;s=A", displayName: "A",
                                                         value: "correct", dataType: "Int32", statusCode: 0,
                                                         sourceTimestamp: now, serverTimestamp: nil)],
                                    session: sessionId)
        await db.saveEventRows([StoredEventRow(timestamp: now, sourceNodeId: "i=2253", eventType: "Alarm",
                                               message: "correct", severity: 500, fieldsJson: "{}")], session: sessionId)

        let changes = await db.getDataChanges(filter: LocalHistoryFilter(), before: nil, limit: 10)
        XCTAssertEqual(changes.map(\.value), ["correct", "ahead"], "Newest received first")
        let latest = try XCTUnwrap(changes.first)
        XCTAssertNotNil(latest.receivedDate)
        XCTAssertEqual(latest.sourceTimestamp, HistoryTimestamp.string(from: now))
        XCTAssertNil(latest.serverTimestamp)
        XCTAssertEqual(changes.last?.serverTimestamp, HistoryTimestamp.string(from: future))
        let events = await db.getEvents(filter: LocalHistoryFilter(), before: nil, limit: 10)
        XCTAssertEqual(events.map(\.message), ["correct", "ahead"])

        // Paging continues by receive order.
        let firstPage = await db.getDataChanges(filter: LocalHistoryFilter(), before: nil, limit: 1)
        let secondPage = await db.getDataChanges(filter: LocalHistoryFilter(), before: firstPage.last?.cursor, limit: 1)
        XCTAssertEqual(secondPage.map(\.value), ["ahead"])

        let timeline = await db.getSessionEntries(sessionId, kinds: [.dataChange, .event])
        XCTAssertEqual(timeline.map(\.value), ["correct", "correct", "ahead", "ahead"])
        XCTAssertEqual(timeline.filter { $0.kind == .dataChange }.map(\.value), ["correct", "ahead"])
        let ahead = try XCTUnwrap(timeline.first { $0.kind == .dataChange && $0.value == "ahead" })
        XCTAssertLessThan(ahead.timestamp, Date().addingTimeInterval(60), "The timeline places it when it arrived")
        XCTAssertEqual(ahead.sourceTimestamp.map(HistoryTimestamp.string(from:)), HistoryTimestamp.string(from: future))
        await db.endSession(sessionId)
    }

    // Migration v3 -> v4

    func test_v3Database_gainsReceiveColumnsAndKeepsOldRowsReadable() async throws {
        let folder = makeFolder()
        let url = folder.appending(path: "test.sqlite")
        let v3 = makeDatabase(in: folder)
        let sessionId = try await startedSession(v3, "opc.tcp://plc:4840")
        await v3.endSession(sessionId)
        await v3.close()
        // Back to the v3 layout: rows without receive time.
        withRawDatabase(at: url) { raw in
            exec(raw, "DROP INDEX idx_data_changes_session_received")
            exec(raw, "DROP INDEX idx_events_session_received")
            for column in ["received_at", "source_timestamp", "server_timestamp"] {
                exec(raw, "ALTER TABLE data_changes DROP COLUMN \(column)")
            }
            exec(raw, "ALTER TABLE events DROP COLUMN received_at")
            for second in 0..<3 {
                exec(raw, "INSERT INTO data_changes (timestamp, node_id, value, status_code, session_id) VALUES ('2024-01-01T08:00:0\(second).000Z', 'ns=2;s=T', '\(second)', 0, \(sessionId))")
            }
            exec(raw, "UPDATE sessions SET data_count = NULL")
            exec(raw, "PRAGMA user_version = 3")
        }

        let db = makeDatabase(in: folder)
        let entries = await db.getSessionEntries(sessionId, kinds: [.dataChange])
        XCTAssertEqual(entries.map(\.value), ["2", "1", "0"], "Old rows sort by their stored time")
        let rows = await db.getDataChanges(filter: LocalHistoryFilter(), before: nil, limit: 10)
        XCTAssertEqual(rows.map(\.value), ["2", "1", "0"])
        XCTAssertNil(rows.first?.receivedAt)
        await db.close()
        withRawDatabase(at: url) { raw in
            XCTAssertEqual(texts(raw, "PRAGMA user_version"), ["4"])
            XCTAssertEqual(texts(raw, "SELECT name FROM sqlite_master WHERE name = 'idx_data_changes_session_received'"),
                           ["idx_data_changes_session_received"])
            XCTAssertTrue(texts(raw, "SELECT name FROM pragma_table_info('data_changes')").contains("server_timestamp"))
        }
    }

    // Migration v2 -> v3

    func test_v2Database_isMigratedToMillisecondTimestamps() async throws {
        let folder = makeFolder()
        let url = folder.appending(path: "test.sqlite")
        withRawDatabase(at: url) { raw in
            exec(raw, """
                CREATE TABLE connection_history (id INTEGER PRIMARY KEY AUTOINCREMENT, endpoint_url TEXT NOT NULL,
                    security_mode TEXT, security_policy TEXT, username_hash TEXT, connected_at TEXT,
                    disconnected_at TEXT, status TEXT, session_id INTEGER)
            """)
            exec(raw, """
                CREATE TABLE sessions (id INTEGER PRIMARY KEY AUTOINCREMENT, endpoint_url TEXT NOT NULL,
                    started_at TEXT NOT NULL, ended_at TEXT, name TEXT, notes TEXT)
            """)
            exec(raw, """
                CREATE TABLE data_changes (id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp TEXT NOT NULL,
                    node_id TEXT NOT NULL, display_name TEXT, value TEXT, data_type TEXT, status_code INTEGER,
                    created_at TEXT DEFAULT CURRENT_TIMESTAMP, session_id INTEGER)
            """)
            exec(raw, "CREATE TABLE monitored_items_config (id INTEGER PRIMARY KEY, node_id TEXT)")
            exec(raw, "INSERT INTO sessions (endpoint_url, started_at, ended_at) VALUES ('opc.tcp://old:4840', '2024-01-01T08:00:00Z', '2024-01-01T09:00:00Z')")
            exec(raw, "INSERT INTO connection_history (endpoint_url, username_hash, connected_at, status, session_id) VALUES ('opc.tcp://old:4840', 'abc123', '2024-01-01T08:00:00Z', 'connected', 1)")
            for second in 0..<30 {
                exec(raw, "INSERT INTO data_changes (timestamp, node_id, value, status_code, session_id) VALUES ('2024-01-01T08:00:\(String(format: "%02d", second))Z', 'ns=2;s=T', '\(second)', 0, 1)")
            }
            exec(raw, "PRAGMA user_version = 2")
        }

        let db = makeDatabase(in: folder)
        let sessions = await db.getSessions()
        let session = try XCTUnwrap(sessions.first)
        XCTAssertEqual(session.startedAt, HistoryTimestamp.date(from: "2024-01-01T08:00:00.000Z"))
        XCTAssertEqual(session.dataChangeCount, 30)
        // Legacy rows are readable before the background conversion ran.
        let before = await db.getSessionEntries(session.id, limit: 5)
        XCTAssertEqual(before.first?.value, "29")
        XCTAssertNotEqual(before.first?.timestamp, .distantPast)

        let moreWork = await db.migrateLegacyTimestamps()
        XCTAssertFalse(moreWork)
        await db.close()

        withRawDatabase(at: url) { raw in
            XCTAssertEqual(texts(raw, "PRAGMA user_version"), ["4"])
            XCTAssertTrue(texts(raw, "SELECT timestamp FROM data_changes").allSatisfy { $0.count == 24 && $0.hasSuffix("Z") })
            XCTAssertEqual(texts(raw, "SELECT started_at FROM sessions"), ["2024-01-01T08:00:00.000Z"])
            XCTAssertEqual(texts(raw, "SELECT connected_at FROM connection_history"), ["2024-01-01T08:00:00.000Z"])
            XCTAssertEqual(texts(raw, "SELECT username_hash FROM connection_history"), ["abc123"])
            XCTAssertTrue(texts(raw, "SELECT name FROM sqlite_master WHERE name = 'monitored_items_config'").isEmpty)
            XCTAssertTrue(texts(raw, "SELECT key FROM meta WHERE key LIKE 'legacy_ts.%'").isEmpty)
        }
    }

    // Timeline search and paging

    func test_timelineSearch_findsEntriesBeyondTheLoadedPage() async throws {
        let db = makeDatabase()
        let sessionId = try await startedSession(db, "opc.tcp://plc:4840")
        // The data changes are newer than the error, which is not on the first page.
        let base = Date().addingTimeInterval(3600)
        await db.saveLogEntry(category: .error, message: "BadTimeout on read", session: sessionId)
        // Received later than the log entry (the timeline sorts by receive time).
        try await Task.sleep(for: .milliseconds(5))
        var rows: [StoredDataChangeRow] = []
        for index in 0..<200 {
            rows.append(StoredDataChangeRow(timestamp: base.addingTimeInterval(Double(index)), nodeId: "ns=2;s=V\(index % 7)",
                                            displayName: "V", value: "\(index)", dataType: "Int32",
                                            statusCode: index == 3 ? 0x800A_0000 : 0))
        }
        await db.saveDataChangeRows(rows, session: sessionId)

        let page = await db.getSessionEntries(sessionId, limit: 10)
        XCTAssertFalse(page.contains { $0.kind == .error })
        let found = await db.getSessionEntries(sessionId, limit: 10, search: "badtimeout")
        XCTAssertEqual(found.map(\.kind), [.error])
        let byStatus = await db.getSessionEntries(sessionId, limit: 10, search: "0x800A0000")
        XCTAssertEqual(byStatus.map(\.value), ["3"])
        let wildcard = await db.getSessionEntries(sessionId, limit: 10, search: "%")
        XCTAssertTrue(wildcard.isEmpty, "% must be matched literally")
        await db.endSession(sessionId)
    }

    func test_timelinePaging_coversEveryEntryOnceAcrossTables() async throws {
        let db = makeDatabase()
        let sessionId = try await startedSession(db, "opc.tcp://plc:4840")
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        var rows: [StoredDataChangeRow] = []
        for index in 0..<23 {
            // Ten entries share one timestamp to exercise the tie-breakers.
            rows.append(StoredDataChangeRow(timestamp: time.addingTimeInterval(index < 10 ? 0 : Double(index)),
                                            nodeId: "ns=2;s=A", displayName: "A", value: "\(index)",
                                            dataType: "Int32", statusCode: 0))
        }
        await db.saveDataChangeRows(rows, session: sessionId)
        await db.saveEventRows([StoredEventRow(timestamp: time, sourceNodeId: "i=2253", eventType: "Alarm",
                                               message: "same time", severity: 500, fieldsJson: "{}")], session: sessionId)
        await db.saveLogEntry(category: .note, message: "note", session: sessionId)

        var seen: [String] = []
        var cursor: SessionTimelineCursor?
        repeat {
            let page = await db.getSessionEntries(sessionId, limit: 7, after: cursor)
            seen += page.map(\.id)
            cursor = page.count == 7 ? page.last?.cursor : nil
        } while cursor != nil
        XCTAssertEqual(seen.count, 25)
        XCTAssertEqual(Set(seen).count, 25)
        let all = await db.getSessionEntries(sessionId, limit: nil)
        XCTAssertEqual(all.map(\.id), seen)

        var ascending: [String] = []
        cursor = nil
        repeat {
            let page = await db.getSessionEntries(sessionId, limit: 6, after: cursor, ascending: true)
            ascending += page.map(\.id)
            cursor = page.count == 6 ? page.last?.cursor : nil
        } while cursor != nil
        XCTAssertEqual(ascending, seen.reversed())
        await db.endSession(sessionId)
    }

    // Export

    func test_export_writesMillisecondsAndExcelVariant() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        let sessionId = try await startedSession(db, "opc.tcp://plc:4840")
        await db.saveDataChangeSync(timestamp: Date(timeIntervalSince1970: 1_700_000_000.123), nodeId: "ns=2;s=A",
                                    displayName: "=SUM(A1)", valueDescription: "1;2", dataType: "String",
                                    statusCode: 0x8034_0000, session: sessionId)
        await db.endSession(sessionId)

        let csvURL = folder.appending(path: "plain.csv")
        _ = try await db.exportSession(sessionId, format: .csv, to: csvURL)
        let csv = try String(contentsOf: csvURL, encoding: .utf8)
        XCTAssertTrue(csv.contains("2023-11-14T22:13:20.123Z"))
        XCTAssertTrue(csv.contains("0x80340000"))

        let excelURL = folder.appending(path: "excel.csv")
        _ = try await db.exportSession(sessionId, format: .csv, excelCompatible: true, to: excelURL)
        let data = try Data(contentsOf: excelURL)
        XCTAssertEqual(Array(data.prefix(3)), [0xEF, 0xBB, 0xBF])
        let excel = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(excel.contains("\r\n"))
        XCTAssertTrue(excel.contains("'=SUM(A1)"), "Formulas from the server must not run in Excel")
        XCTAssertTrue(excel.contains("\"1;2\""))
    }

    func test_export_streamsManyPagesAndRemovesFileOnCancel() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        let sessionId = try await startedSession(db, "opc.tcp://plc:4840")
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let rows = (0..<12_000).map {
            StoredDataChangeRow(timestamp: base.addingTimeInterval(Double($0) / 1000), nodeId: "ns=2;s=A",
                                displayName: "A", value: "\($0)", dataType: "Int32", statusCode: 0)
        }
        await db.saveDataChangeRows(rows, session: sessionId)
        await db.endSession(sessionId)

        let url = folder.appending(path: "big.json")
        let written = try await db.exportSession(sessionId, format: .json, to: url)
        XCTAssertEqual(written, 12_000)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let entries = try XCTUnwrap(object["entries"] as? [[String: String]])
        XCTAssertEqual(entries.count, 12_000)
        XCTAssertEqual(entries.first?["value"], "0")
        XCTAssertEqual(entries.last?["value"], "11999")

        let cancelledURL = folder.appending(path: "cancelled.csv")
        let task = Task { try await db.exportSession(sessionId, format: .csv, to: cancelledURL) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("A cancelled export must throw")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cancelledURL.path(percentEncoded: false)))
    }

    func test_csvField_quotesAndGuardsFormulas() {
        XCTAssertEqual(SessionExportWriter.csvField("plain"), "plain")
        XCTAssertEqual(SessionExportWriter.csvField("a,b"), "\"a,b\"")
        XCTAssertEqual(SessionExportWriter.csvField("say \"hi\""), "\"say \"\"hi\"\"\"")
        XCTAssertEqual(SessionExportWriter.csvField("=1+1", separator: ";", guardFormulas: true), "'=1+1")
        XCTAssertEqual(SessionExportWriter.csvField("-12.5", separator: ";", guardFormulas: true), "-12.5")
        XCTAssertEqual(SessionExportWriter.csvField("a;b", separator: ";"), "\"a;b\"")
    }

    // Selection rule after connect

    func test_sessionSelection_followsNewRecordingOnlyFromPreviousActive() {
        XCTAssertEqual(SessionSelection.next(current: [], previousActive: nil, newActive: 5, available: [5, 4]), [5])
        XCTAssertEqual(SessionSelection.next(current: [4], previousActive: 4, newActive: 5, available: [5, 4]), [5])
        // A deliberately chosen older session stays selected.
        XCTAssertEqual(SessionSelection.next(current: [2], previousActive: 4, newActive: 5, available: [5, 4, 2]), [2])
        // Deleted selection falls back to the newest.
        XCTAssertEqual(SessionSelection.next(current: [9], previousActive: nil, newActive: nil, available: [5, 4]), [5])
    }
}

/// Starts a recording session and fails the test when none was created.
func startedSession(_ db: DatabaseManager, _ endpointUrl: String,
                    file: StaticString = #filePath, line: UInt = #line) async throws -> Int64 {
    let id = await db.startSession(endpointUrl: endpointUrl)
    return try XCTUnwrap(id, "startSession failed", file: file, line: line)
}
