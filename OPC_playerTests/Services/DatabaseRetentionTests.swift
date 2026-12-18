//
//  DatabaseRetentionTests.swift
//  OPC_playerTests
//
//  Retention (age and size), "clear old", cached session counts, error
//  paths, connection records, disk-space pause, optimize, backup/restore of
//  the history database. Every test uses its own temporary database.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
import SQLite3
import Synchronization
@testable import OPC_player

/// Adjustable wall clock for the database (sessions, writes, log entries).
final class TestClock: Sendable {
    private let value: Mutex<Date>
    init(_ date: Date = Date()) { value = Mutex(date) }
    var now: Date { value.withLock { $0 } }
    func set(_ date: Date) { value.withLock { $0 = date } }
}

final class DatabaseRetentionTests: XCTestCase {

    private func makeFolder() -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "OPC_playerTests-Retention-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock {
            // Restore permissions changed by a test before removing the folder.
            if let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) {
                for file in files {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o644],
                                                           ofItemAtPath: folder.appending(path: file).path(percentEncoded: false))
                }
            }
            try? FileManager.default.removeItem(at: folder)
        }
        return folder
    }

    private func makeDatabase(in folder: URL, clock: TestClock? = nil) -> DatabaseManager {
        let db: DatabaseManager
        if let clock {
            db = DatabaseManager(databaseURL: folder.appending(path: "test.sqlite"), now: { clock.now })
        } else {
            db = DatabaseManager(databaseURL: folder.appending(path: "test.sqlite"))
        }
        addTeardownBlock { await db.close() }
        return db
    }

    private func withRawDatabase(at url: URL, _ body: (OpaquePointer?) -> Void) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path(percentEncoded: false), &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        body(db)
    }

    private func scalar(_ db: OpaquePointer?, _ sql: String) -> Int64? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(stmt, 0)
    }

    private func rows(_ count: Int, node: String = "ns=2;s=A", start: Date, value: String? = nil) -> [StoredDataChangeRow] {
        (0..<count).map {
            StoredDataChangeRow(timestamp: start.addingTimeInterval(Double($0) / 100), nodeId: node, displayName: "A",
                                value: value ?? "\($0)", dataType: "Int32", statusCode: 0)
        }
    }

    // Age retention

    func test_purge_deletesWholeOldSessionsAndKeepsActiveAndRecent() async throws {
        let folder = makeFolder()
        let clock = TestClock(Date().addingTimeInterval(-40 * 86_400))
        let db = makeDatabase(in: folder, clock: clock)

        // 40 days ago: a complete session with entries in every table.
        let old = try await startedSession(db, "opc.tcp://old:4840")
        await db.saveConnectionStart(endpointUrl: "opc.tcp://old:4840", securityMode: "None", securityPolicy: "None",
                                     username: nil, session: old)
        await db.saveDataChangeRows(rows(10, start: clock.now), session: old)
        await db.saveEventRows([StoredEventRow(timestamp: clock.now, sourceNodeId: "i=2253", eventType: "E",
                                               message: "m", severity: 1, fieldsJson: "{}")], session: old)
        await db.saveMethodCall(timestamp: clock.now, methodNodeId: "ns=2;s=M", objectNodeId: "ns=2;s=O",
                                methodName: "M", inputArguments: "", outputArguments: "", statusCode: "Good",
                                succeeded: true, session: old)
        await db.saveWrite(nodeId: "ns=2;s=W", displayName: "W", value: "1", dataType: "Int32", succeeded: true,
                           status: "Good", session: old)
        await db.saveLogEntry(category: .note, message: "old note", session: old)
        await db.endSession(old, reason: .disconnected)
        await db.saveLogEntry(category: .note, message: "old orphan")

        // A session that started long ago and is still recording.
        let running = try await startedSession(db, "opc.tcp://running:4840")
        await db.saveLogEntry(category: .note, message: "running old note", session: running)

        clock.set(Date())
        let recent = try await startedSession(db, "opc.tcp://new:4840")
        await db.saveDataChangeRows(rows(5, start: clock.now), session: recent)
        await db.endSession(recent)
        await db.saveLogEntry(category: .note, message: "recent orphan")
        await db.saveLogEntry(category: .note, message: "running new note", session: running)

        let result = await db.deleteOldRecords(olderThanDays: 30)
        XCTAssertTrue(result.completed)
        XCTAssertEqual(result.sessionsDeleted, 1)

        let sessions = await db.getSessions()
        XCTAssertEqual(Set(sessions.map(\.id)), [running, recent])
        let oldEntries = await db.getSessionEntries(old, limit: nil)
        XCTAssertTrue(oldEntries.isEmpty)
        let connections = await db.getConnectionHistory(limit: 10)
        XCTAssertTrue(connections.isEmpty, "The connection record of the old session goes with it")
        let runningEntries = await db.getSessionEntries(running, limit: nil)
        XCTAssertEqual(runningEntries.map(\.title), ["running new note"],
                       "Only the recent note of the running session stays")
        let runningSession = try XCTUnwrap(sessions.first { $0.id == running })
        XCTAssertEqual(runningSession.logCount, 1, "Live counts follow the trimmed rows")
        XCTAssertEqual(sessions.first { $0.id == recent }?.dataChangeCount, 5)
        await db.endSession(running)
    }

    func test_purge_deletesOldEntriesWithoutSessionByLocalInsertTime() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        // A server clock in the future must not protect a row, nor a 1970
        // clock delete one: only the local insert time counts.
        await db.saveDataChangeSync(timestamp: Date().addingTimeInterval(400 * 86_400), nodeId: "ns=2;s=Future",
                                    displayName: "F", valueDescription: "1", dataType: "Int32", statusCode: 0)
        await db.saveDataChangeSync(timestamp: Date(timeIntervalSince1970: 0), nodeId: "ns=2;s=Epoch", displayName: "E",
                                    valueDescription: "1", dataType: "Int32", statusCode: 0)
        await db.close()
        withRawDatabase(at: folder.appending(path: "test.sqlite")) { raw in
            XCTAssertEqual(sqlite3_exec(raw, "UPDATE data_changes SET created_at = '2020-01-01 00:00:00' WHERE node_id = 'ns=2;s=Future'", nil, nil, nil), SQLITE_OK)
        }

        let result = await db.purgeHistory(olderThan: Date().addingTimeInterval(-86_400))
        XCTAssertEqual(result.rowsDeleted, 1)
        let remaining = await db.getRecentDataChanges(limit: 10)
        XCTAssertEqual(remaining.map(\.nodeId), ["ns=2;s=Epoch"])
    }

    func test_deleteSession_removesMoreRowsThanOneBatch() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        let id = try await startedSession(db, "opc.tcp://big:4840")
        await db.saveDataChangeRows(rows(25_000, start: Date()), session: id)
        await db.endSession(id)
        let deleted = await db.deleteSession(id)
        XCTAssertTrue(deleted)
        let stats = await db.getDatabaseStats()
        XCTAssertEqual(stats.dataChangeCount, 0)
        XCTAssertEqual(stats.sessionCount, 0)
    }

    // Size limit

    func test_trimToSize_deletesOldestClosedSessionsFirst() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        let padding = String(repeating: "x", count: 400)
        var ids: [Int64] = []
        for index in 0..<4 {
            let id = try await startedSession(db, "opc.tcp://s\(index):4840")
            await db.saveDataChangeRows(rows(1500, start: Date(), value: padding), session: id)
            await db.endSession(id)
            ids.append(id)
            try await Task.sleep(for: .milliseconds(5))
        }
        let active = try await startedSession(db, "opc.tcp://live:4840")
        await db.saveDataChangeRows(rows(100, start: Date()), session: active)

        let used = await db.getDatabaseStats().usedBytes
        let result = await db.trimHistory(toMaxBytes: used / 2)
        XCTAssertTrue(result.completed)
        XCTAssertGreaterThanOrEqual(result.sessionsDeleted, 2)
        XCTAssertLessThanOrEqual(result.bytesAfter, used / 2)

        let remaining = await db.getSessions().map(\.id)
        XCTAssertTrue(remaining.contains(active), "The recording session is never deleted")
        XCTAssertTrue(remaining.contains(ids[3]), "The newest closed session stays")
        XCTAssertFalse(remaining.contains(ids[0]), "The oldest session goes first")
        await db.endSession(active)
    }

    func test_trimToSize_keepsRecordingsWhenOtherDataExceedsTheLimit() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        let closed = try await startedSession(db, "opc.tcp://old:4840")
        await db.saveDataChangeRows(rows(500, start: Date()), session: closed)
        await db.endSession(closed)
        // Imported NodeSets are kept by the size limit and are larger than it.
        let xml = String(repeating: "<UAVariable NodeId=\"ns=1;i=1\"/>", count: 40_000)
        let imported = await db.saveNodeSetImport(filename: "big.xml", namespaceUri: nil, nodeCount: 1, content: xml)
        XCTAssertTrue(imported)

        let result = await db.trimHistory(toMaxBytes: Int64(xml.utf8.count / 2))
        XCTAssertTrue(result.limitUnreachable)
        XCTAssertEqual(result.sessionsDeleted, 0)
        XCTAssertEqual(result.rowsDeleted, 0)
        let sessions = await db.getSessions().map(\.id)
        XCTAssertEqual(sessions, [closed], "Recordings stay when deleting them can't reach the limit")
    }

    func test_enforceRetention_withPolicy() async throws {
        let folder = makeFolder()
        let clock = TestClock(Date().addingTimeInterval(-10 * 86_400))
        let db = makeDatabase(in: folder, clock: clock)
        let old = try await startedSession(db, "opc.tcp://a:4840")
        await db.endSession(old)
        clock.set(Date())
        let fresh = try await startedSession(db, "opc.tcp://b:4840")
        await db.endSession(fresh)

        let keepAll = await db.enforceRetention(HistoryRetentionPolicy(automatic: true, maxAgeDays: 0, maxSizeMB: 0))
        XCTAssertEqual(keepAll.sessionsDeleted, 0)
        let week = await db.enforceRetention(HistoryRetentionPolicy(automatic: true, maxAgeDays: 7, maxSizeMB: 0))
        XCTAssertEqual(week.sessionsDeleted, 1)
        let sessions = await db.getSessions()
        XCTAssertEqual(sessions.map(\.id), [fresh])
    }

    func test_retentionPolicy_roundTripsThroughUserDefaults() throws {
        let suite = "OPC_playerTests.retention.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        XCTAssertEqual(HistoryRetentionPolicy.load(from: defaults), HistoryRetentionPolicy())
        let custom = HistoryRetentionPolicy(automatic: false, maxAgeDays: 90, maxSizeMB: 1024, minFreeDiskMB: 0)
        custom.save(to: defaults)
        XCTAssertEqual(HistoryRetentionPolicy.load(from: defaults), custom)
        XCTAssertEqual(custom.maxSizeBytes, 1024 * 1_048_576)
    }

    // Counts

    func test_sessionCounts_liveCachedAndLateArrivals() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        let id = try await startedSession(db, "opc.tcp://plc:4840")
        await db.saveDataChangeRows(rows(3, start: Date()), session: id)
        await db.saveLogEntry(category: .note, message: "n", session: id)
        var session = await db.getSession(id)
        XCTAssertEqual(session?.dataChangeCount, 3)
        XCTAssertEqual(session?.isActive, true)
        await db.endSession(id)
        // A notification batch that was already queued lands after the end.
        await db.saveDataChangeRows(rows(2, start: Date()), session: id)
        session = await db.getSession(id)
        XCTAssertEqual(session?.dataChangeCount, 5)
        XCTAssertEqual(session?.logCount, 1)
        XCTAssertEqual(session?.isActive, false)
        let total = await db.countSessions()
        XCTAssertEqual(total, 1)
    }

    // Connection records

    func test_connectionRecord_closedWithReasonAndInterruptedAfterRestart() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        let first = try await startedSession(db, "opc.tcp://a:4840")
        let rowId = await db.saveConnectionStart(endpointUrl: "opc.tcp://a:4840", securityMode: "None",
                                                 securityPolicy: "None", username: "operator", session: first)
        XCTAssertNotNil(rowId)
        await db.endSession(first, reason: .disconnected)
        var history = await db.getConnectionHistory(limit: 10)
        XCTAssertEqual(history.first?.status, "disconnected")
        XCTAssertNotNil(history.first?.disconnectedDate)

        // App ends while a second connection records.
        let second = try await startedSession(db, "opc.tcp://b:4840")
        await db.saveConnectionStart(endpointUrl: "opc.tcp://b:4840", securityMode: "None", securityPolicy: "None",
                                     username: nil, session: second)
        await db.close()

        let relaunched = makeDatabase(in: folder)
        history = await relaunched.getConnectionHistory(limit: 10)
        XCTAssertEqual(history.first { $0.endpointUrl == "opc.tcp://b:4840" }?.status, "interrupted")
        let session = await relaunched.getSession(second)
        XCTAssertEqual(session?.wasInterrupted, true)
        XCTAssertNotNil(session?.endedAt)
        XCTAssertEqual(session?.isActive, false)
    }

    func test_recordingStopped_keepsConnectionOpenAndRestartedRecordingClosesIt() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        let first = try await startedSession(db, "opc.tcp://a:4840")
        let saved = await db.saveConnectionStart(endpointUrl: "opc.tcp://a:4840", securityMode: "None",
                                                 securityPolicy: "None", username: nil, session: first)
        let row = try XCTUnwrap(saved)
        await db.endSession(first, reason: .recordingStopped)
        var record = await db.getConnectionHistory(limit: 10).first
        XCTAssertEqual(record?.status, "connected", "Stopping the recording does not end the connection")
        XCTAssertNil(record?.disconnectedAt)

        // Recording on again while connected: the record moves to the new session.
        let restarted = await db.startSession(endpointUrl: "opc.tcp://a:4840", connection: row)
        let second = try XCTUnwrap(restarted)
        await db.endSession(second)
        record = await db.getConnectionHistory(limit: 10).first
        XCTAssertEqual(record?.status, "disconnected", "A plain end is a disconnect")
        XCTAssertNotNil(record?.disconnectedDate)
        XCTAssertEqual(record?.sessionId, second)
        let count = await db.getConnectionHistory(limit: 10).count
        XCTAssertEqual(count, 1)
    }

    func test_connectionLost_andExplicitClose() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        let session = try await startedSession(db, "opc.tcp://a:4840")
        await db.saveConnectionStart(endpointUrl: "opc.tcp://a:4840", securityMode: "None", securityPolicy: "None",
                                     username: nil, session: session)
        await db.endSession(session, reason: .connectionLost)
        let lost = await db.getConnectionHistory(limit: 10).first
        XCTAssertEqual(lost?.status, "lost")

        // Connected without recording: closed by its row id.
        let row = await db.saveConnectionStart(endpointUrl: "opc.tcp://b:4840", securityMode: "None",
                                               securityPolicy: "None", username: nil)
        let closed = await db.markConnectionEnded(row, reason: .disconnected)
        XCTAssertTrue(closed)
        let again = await db.markConnectionEnded(row, reason: .connectionLost)
        XCTAssertTrue(again, "The UPDATE runs; the record keeps its first end")
        let record = await db.getConnectionHistory(limit: 10).first { $0.endpointUrl == "opc.tcp://b:4840" }
        XCTAssertEqual(record?.status, "disconnected")
    }

    // Error paths

    func test_failedInsert_returnsNilSessionAndReportsError() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        let existing = try await startedSession(db, "opc.tcp://a:4840")
        await db.saveLogEntry(category: .note, message: "x", session: existing)
        await db.endSession(existing)
        await db.close()
        let file = folder.appending(path: "test.sqlite").path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file)

        let readOnly = makeDatabase(in: folder)
        let started = await readOnly.startSession(endpointUrl: "opc.tcp://b:4840")
        XCTAssertNil(started, "A failed INSERT must not hand out the id of another row")
        let saved = await readOnly.saveDataChangeSync(timestamp: Date(), nodeId: "ns=2;s=A", displayName: "A",
                                                      valueDescription: "1", dataType: "Int32", statusCode: 0)
        XCTAssertFalse(saved)
        let deleted = await readOnly.deleteSession(existing)
        XCTAssertFalse(deleted)
        let health = await readOnly.currentHealth()
        XCTAssertGreaterThan(health.consecutiveFailures, 0)
        XCTAssertNotNil(health.lastError)
        await readOnly.close()

        // SQLite created -wal/-shm with the file's read-only mode as well.
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file + suffix)
        }
        let writable = makeDatabase(in: folder)
        let ok = await writable.saveDataChangeSync(timestamp: Date(), nodeId: "ns=2;s=A", displayName: "A",
                                                   valueDescription: "1", dataType: "Int32", statusCode: 0)
        XCTAssertTrue(ok, "Writes work again once the file is writable")
    }

    func test_lowDiskSpace_pausesHighVolumeRecording() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        await db.setMinimumFreeDiskSpace(bytes: Int64.max)
        let saved = await db.saveDataChangeSync(timestamp: Date(), nodeId: "ns=2;s=A", displayName: "A",
                                                valueDescription: "1", dataType: "Int32", statusCode: 0)
        XCTAssertFalse(saved)
        var health = await db.currentHealth()
        XCTAssertTrue(health.recordingPausedForDiskSpace)
        XCTAssertEqual(health.droppedRows, 1)
        // Low-volume entries (notes, writes) are still stored.
        let note = await db.saveLogEntry(category: .note, message: "still logged")
        XCTAssertTrue(note)

        await db.setMinimumFreeDiskSpace(bytes: 0)
        let resumed = await db.saveDataChangeSync(timestamp: Date(), nodeId: "ns=2;s=A", displayName: "A",
                                                  valueDescription: "1", dataType: "Int32", statusCode: 0)
        XCTAssertTrue(resumed)
        health = await db.currentHealth()
        XCTAssertFalse(health.recordingPausedForDiskSpace)
    }

    // Optimize

    func test_optimize_freshDatabaseIsIncremental() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        let id = try await startedSession(db, "opc.tcp://a:4840")
        await db.saveDataChangeRows(rows(3000, start: Date(), value: String(repeating: "y", count: 200)), session: id)
        await db.endSession(id)
        await db.deleteSession(id)
        let plan = await db.optimizationPlan()
        XCTAssertEqual(plan.mode, .incremental)
        XCTAssertNil(plan.blockingReason)
        let result = try await db.optimize()
        XCTAssertLessThanOrEqual(result.bytesAfter, result.bytesBefore)
        let stats = await db.getDatabaseStats()
        XCTAssertEqual(stats.freeBytes, 0)
    }

    func test_optimize_rebuildsLegacyDatabaseOnceAndNotWhileRecording() async throws {
        let folder = makeFolder()
        let url = folder.appending(path: "test.sqlite")
        withRawDatabase(at: url) { raw in
            XCTAssertEqual(sqlite3_exec(raw, "CREATE TABLE sessions (id INTEGER PRIMARY KEY AUTOINCREMENT, endpoint_url TEXT NOT NULL, started_at TEXT NOT NULL, ended_at TEXT, name TEXT, notes TEXT); PRAGMA user_version = 2;", nil, nil, nil), SQLITE_OK)
        }
        let db = makeDatabase(in: folder)
        let id = try await startedSession(db, "opc.tcp://a:4840")
        var plan = await db.optimizationPlan()
        XCTAssertEqual(plan.mode, .rebuild)
        XCTAssertEqual(plan.blockingReason, .recordingActive)
        do {
            try await db.optimize()
            XCTFail("A rebuild must be refused while recording")
        } catch {
            XCTAssertEqual(error, .recordingActive)
        }
        await db.endSession(id)
        try await db.optimize()
        plan = await db.optimizationPlan()
        XCTAssertEqual(plan.mode, .incremental, "The rebuild switches the file to incremental vacuum")
        // Still fully usable afterwards.
        let next = await db.startSession(endpointUrl: "opc.tcp://b:4840")
        XCTAssertNotNil(next)
        await db.endSession(next)
    }

    // Backup, open, restore

    func test_backup_openArchive_andRestore() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        let kept = try await startedSession(db, "opc.tcp://backup:4840")
        await db.saveDataChangeRows(rows(50, start: Date()), session: kept)
        await db.endSession(kept)

        let backup = folder.appending(path: "backup.sqlite")
        try await db.backupDatabase(to: backup)

        let archive = try await DatabaseManager.openArchive(at: backup)
        let archived = await archive.getSessions()
        XCTAssertEqual(archived.map(\.id), [kept])
        XCTAssertEqual(archived.first?.dataChangeCount, 50)
        let writeToArchive = await archive.saveLogEntry(category: .note, message: "nope")
        XCTAssertFalse(writeToArchive, "An opened backup is read-only")
        await archive.discardArchive()

        await db.deleteSession(kept)
        let afterDelete = await db.getSessions()
        XCTAssertTrue(afterDelete.isEmpty)

        let restoredResult = try await db.restore(from: backup)
        XCTAssertFalse(restoredResult.automaticCleanupTurnedOff, "A 2.0 backup leaves the cleanup alone")
        XCTAssertTrue(FileManager.default.fileExists(atPath: restoredResult.safetyCopy.path(percentEncoded: false)))
        let restored = await db.getSessions()
        XCTAssertEqual(restored.map(\.id), [kept])
        XCTAssertEqual(restored.first?.dataChangeCount, 50)
        // Recording works on the restored database.
        let next = await db.startSession(endpointUrl: "opc.tcp://after:4840")
        XCTAssertNotNil(next)
        await db.endSession(next)
    }

    /// A connection record still open in this run would address an
    /// unrelated record of the restored history (same id), so a restore
    /// waits for the disconnect; the rebuild of Optimize as well, whose
    /// disconnect would otherwise wait for the whole rebuild.
    func test_restoreAndRebuild_refusedWhileAConnectionRecordIsOpen() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        let kept = try await startedSession(db, "opc.tcp://backup:4840")
        await db.endSession(kept)
        let backup = folder.appending(path: "backup.sqlite")
        try await db.backupDatabase(to: backup)

        let record = await db.saveConnectionStart(endpointUrl: "opc.tcp://open:4840", securityMode: "None",
                                                  securityPolicy: "None", username: nil)
        XCTAssertNotNil(record)
        do {
            _ = try await db.restore(from: backup)
            XCTFail("A restore must wait for the open connection record")
        } catch {
            XCTAssertEqual(error, .connectionOpen)
        }

        let closed = await db.markConnectionEnded(record, reason: .disconnected)
        XCTAssertTrue(closed)
        _ = try await db.restore(from: backup)
        let restored = await db.getSessions()
        XCTAssertEqual(restored.map(\.id), [kept])
    }

    func test_connectionRecordClosedWithItsSession_allowsRestore() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        let session = try await startedSession(db, "opc.tcp://a:4840")
        let record = await db.saveConnectionStart(endpointUrl: "opc.tcp://a:4840", securityMode: "None",
                                                  securityPolicy: "None", username: nil, session: session)
        await db.endSession(session, reason: .recordingStopped)
        var plan = await db.optimizationPlan()
        XCTAssertEqual(plan.openConnections, 1, "Stopping the recording leaves the connection open")

        // Recording on again moves the record; the disconnect closes both.
        let started = await db.startSession(endpointUrl: "opc.tcp://a:4840", connection: record)
        let restarted = try XCTUnwrap(started)
        await db.endSession(restarted)
        plan = await db.optimizationPlan()
        XCTAssertEqual(plan.openConnections, 0)
        let backup = folder.appending(path: "backup.sqlite")
        try await db.backupDatabase(to: backup)
        _ = try await db.restore(from: backup)
    }

    func test_rebuildPlan_blockedByOpenConnection() {
        let plan = OptimizationPlan(mode: .rebuild, fileBytes: 0, usedBytes: 0, reclaimableBytes: 0,
                                    requiredFreeBytes: 0, availableBytes: nil, activeRecordings: 0, openConnections: 1)
        XCTAssertEqual(plan.blockingReason, .connectionOpen)
        let incremental = OptimizationPlan(mode: .incremental, fileBytes: 0, usedBytes: 0, reclaimableBytes: 0,
                                           requiredFreeBytes: 0, availableBytes: nil, activeRecordings: 0,
                                           openConnections: 1)
        XCTAssertNil(incremental.blockingReason, "Small steps never block a connection")
    }

    func test_purgeResult_keepsTheBusyFlagWhenCombined() {
        var skipped = PurgeResult()
        skipped.completed = false
        skipped.skippedBusy = true
        let combined = PurgeResult() + skipped
        XCTAssertTrue(combined.skippedBusy)
        XCTAssertFalse(combined.completed)
        XCTAssertFalse((PurgeResult() + PurgeResult()).skippedBusy)
    }

    /// A read whose task is already cancelled returns nothing without
    /// running; a cancelled read never stops the write that follows it.
    func test_cancelledRead_returnsEmptyAndWritesContinue() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        let id = try await startedSession(db, "opc.tcp://a:4840")
        await db.saveDataChangeRows(rows(20, start: Date()), session: id)

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await db.getSessionEntries(id, limit: nil, search: "1")
        }
        let entries = await cancelled.value
        XCTAssertTrue(entries.isEmpty)

        let reader = Task { await db.getDataChanges(filter: LocalHistoryFilter(search: "1"), before: nil, limit: 100) }
        reader.cancel()
        _ = await reader.value
        let saved = await db.saveDataChangeRows(rows(5, start: Date()), session: id)
        XCTAssertTrue(saved, "An interrupt meant for a read must not hit a later write")
        let all = await db.getSessionEntries(id, limit: nil)
        XCTAssertEqual(all.count, 25)
        let health = await db.currentHealth()
        XCTAssertEqual(health.consecutiveFailures, 0)
        await db.endSession(id)
    }

    // Cleanup running while the file is replaced

    /// An old ended session large enough for several delete batches (the
    /// cleanup yields between them) and a recent ended one. Returns both ids.
    private func cleanupFixture(_ db: DatabaseManager, clock: TestClock) async throws -> (old: Int64, recent: Int64) {
        let old = try await startedSession(db, "opc.tcp://old:4840")
        for chunk in 0..<5 {
            let saved = await db.saveDataChangeRows(rows(20_000, start: clock.now.addingTimeInterval(Double(chunk) * 300)),
                                                    session: old)
            XCTAssertTrue(saved)
        }
        await db.endSession(old)
        clock.set(Date())
        let recent = try await startedSession(db, "opc.tcp://recent:4840")
        await db.saveDataChangeRows(rows(10, start: clock.now), session: recent)
        await db.endSession(recent)
        return (old, recent)
    }

    /// Waits until a cleanup is between two batches; false if none shows up.
    private func waitUntilCleanupRuns(_ db: DatabaseManager) async -> Bool {
        for _ in 0..<100_000 {
            if await db.isCleanupRunning { return true }
            await Task.yield()
        }
        return false
    }

    /// A restore while a cleanup is between batches is refused (.busy) and
    /// replaces nothing; the cleanup finishes on the file it started on.
    func test_restoreDuringCleanup_isRefusedAndChangesNothing() async throws {
        let folder = makeFolder()
        let clock = TestClock(Date().addingTimeInterval(-40 * 86_400))
        let db = makeDatabase(in: folder, clock: clock)
        let (old, recent) = try await cleanupFixture(db, clock: clock)
        let backup = folder.appending(path: "backup.sqlite")
        try await db.backupDatabase(to: backup)

        let cleanup = Task { await db.purgeHistory(olderThan: Date().addingTimeInterval(-86_400)) }
        let running = await waitUntilCleanupRuns(db)
        XCTAssertTrue(running, "The cleanup must still be between its batches")
        do {
            _ = try await db.restore(from: backup)
            XCTFail("A restore must wait for the running cleanup")
        } catch {
            XCTAssertEqual(error, .busy)
        }

        let result = await cleanup.value
        XCTAssertTrue(result.completed, "The file was not replaced under the cleanup")
        XCTAssertEqual(result.sessionsDeleted, 1)
        let sessions = await db.getSessions()
        XCTAssertEqual(sessions.map(\.id), [recent], "The backup (with the old session) was not restored")
        let oldEntries = await db.getSessionEntries(old, limit: 1)
        XCTAssertTrue(oldEntries.isEmpty)
    }

    /// Two cleanups at once (the automatic one and one started by hand):
    /// exactly one runs, the other reports that it was skipped.
    func test_parallelCleanups_oneIsSkippedAsBusy() async throws {
        let folder = makeFolder()
        let clock = TestClock(Date().addingTimeInterval(-40 * 86_400))
        let db = makeDatabase(in: folder, clock: clock)
        _ = try await cleanupFixture(db, clock: clock)
        let cutoff = Date().addingTimeInterval(-86_400)

        let first = Task { await db.purgeHistory(olderThan: cutoff) }
        let running = await waitUntilCleanupRuns(db)
        XCTAssertTrue(running)
        let second = await db.purgeHistory(olderThan: cutoff)
        let firstResult = await first.value

        XCTAssertEqual([firstResult.skippedBusy, second.skippedBusy].filter { $0 }.count, 1)
        XCTAssertTrue(second.skippedBusy)
        XCTAssertEqual(second.outcome, .skippedBusy)
        XCTAssertEqual(second.sessionsDeleted, 0)
        XCTAssertTrue(firstResult.completed)
        XCTAssertEqual(firstResult.sessionsDeleted, 1)
        XCTAssertEqual(firstResult.outcome, .finished)
    }

    /// The cleanup by hand deleted something before the automatic one took
    /// over: the user hears what was deleted, not only "another cleanup".
    func test_purgeOutcome_reportsWorkDoneBeforeBeingSkipped() {
        let partly = PurgeResult(sessionsDeleted: 2, rowsDeleted: 40) + PurgeResult(completed: false, skippedBusy: true)
        XCTAssertEqual(partly.outcome, .finished)
        XCTAssertEqual(PurgeResult(completed: false, skippedBusy: true).outcome, .skippedBusy)
        XCTAssertEqual(PurgeResult(completed: false).outcome, .failed)
        XCTAssertEqual(PurgeResult().outcome, .finished)
    }

    /// A long search cancelled while SQLite runs it stops (interrupt), and
    /// neither the next write nor the health of the recording is affected.
    func test_searchCancelledMidQuery_doesNotHitTheNextWrite() async throws {
        let folder = makeFolder()
        let db = makeDatabase(in: folder)
        let id = try await startedSession(db, "opc.tcp://search:4840")
        for chunk in 0..<5 {
            await db.saveDataChangeRows(rows(20_000, start: Date().addingTimeInterval(Double(chunk) * 300)), session: id)
        }

        for delay in [1, 5, 20] {
            // No row matches: SQLite scans the whole session.
            let search = Task { await db.getSessionEntries(id, limit: 50, search: "no-such-value") }
            try await Task.sleep(for: .milliseconds(delay))
            search.cancel()
            let found = await search.value
            XCTAssertTrue(found.isEmpty)

            let saved = await db.saveDataChangeRows(rows(3, start: Date()), session: id)
            XCTAssertTrue(saved, "An interrupt meant for the search must not hit the write after it")
            let health = await db.currentHealth()
            XCTAssertEqual(health.consecutiveFailures, 0)
        }
        let session = await db.getSession(id)
        XCTAssertEqual(session?.dataChangeCount, 100_009)
        await db.endSession(id)
    }

    func test_openArchive_rejectsNonDatabaseFiles() async throws {
        let folder = makeFolder()
        let junk = folder.appending(path: "junk.sqlite")
        try Data("definitely not sqlite".utf8).write(to: junk)
        do {
            _ = try await DatabaseManager.openArchive(at: junk)
            XCTFail("A random file must not open as history")
        } catch {
            XCTAssertNotNil(error.errorDescription)
        }
        let empty = folder.appending(path: "empty.sqlite")
        withRawDatabase(at: empty) { raw in
            XCTAssertEqual(sqlite3_exec(raw, "CREATE TABLE other (x)", nil, nil, nil), SQLITE_OK)
        }
        do {
            _ = try await DatabaseManager.openArchive(at: empty)
            XCTFail("A foreign database must not open as history")
        } catch {
            XCTAssertEqual(error, .notAHistoryDatabase)
        }
    }
}
