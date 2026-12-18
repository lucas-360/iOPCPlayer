//
//  DatabaseUpgradeTests.swift
//  OPC_playerTests
//
//  A history database written by 1.x (exact schema v2 as 1.x created it,
//  second-precision timestamps, connection records that were never closed)
//  opened by this version: nothing is deleted by the automatic cleanup,
//  connection records keep a truthful status and crashed sessions end in
//  the millisecond format. Every test uses its own temporary database and
//  settings suite.
//  Author: Lucas Abdulwahed
//

import XCTest
import SQLite3
@testable import OPC_player

final class DatabaseUpgradeTests: XCTestCase {

    /// 2026-10-20 12:00 UTC: session 1 (July) is older than the 90-day default.
    private let now = Date(timeIntervalSince1970: 1_792_497_600)

    private func makeDatabaseURL() -> URL {
        let folder = TestDatabase.folder.appending(path: "Upgrade-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appending(path: "opcua_data.sqlite")
    }

    /// A settings suite of this test (removed after it) and its name, which
    /// the database opens itself.
    private func makeSettings() -> (defaults: UserDefaults, name: String) {
        let suite = TestDefaults.makeNamed("DatabaseUpgrade")
        let name = suite.name
        addTeardownBlock { TestDefaults.remove(named: name) }
        return suite
    }

    /// The app database role, reading its retention policy from the suite.
    private func makeAppDatabase(at url: URL, settingsSuite: String) -> DatabaseManager {
        let clock = TestClock(now)
        let db = DatabaseManager(databaseURL: url, role: .app, settingsSuite: settingsSuite, now: { clock.now })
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

    private func scalar(_ db: OpaquePointer?, _ sql: String) -> Int64? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(stmt, 0)
    }

    private func text(_ db: OpaquePointer?, _ sql: String) -> String? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW,
              let raw = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: raw)
    }

    /// Row counts of every recorded table plus the session names, compared
    /// before and after the upgrade.
    private func snapshot(of url: URL) -> [String: Int64] {
        var result: [String: Int64] = [:]
        withRawDatabase(at: url) { db in
            for table in ["sessions", "data_changes", "events", "method_calls", "write_operations",
                          "session_log", "connection_history", "nodeset_imports"] {
                result[table] = scalar(db, "SELECT COUNT(*) FROM \(table)")
            }
            result["named sessions"] = scalar(db, "SELECT COUNT(*) FROM sessions WHERE name IS NOT NULL AND notes IS NOT NULL")
        }
        return result
    }

    /// The tables, columns, indexes and user_version exactly as 1.x left
    /// them (migration to v2 first, then its createTables with the
    /// session_id columns added by ALTER TABLE), filled with:
    /// session 1 in July (ended, named), session 2 on 1 October (ended),
    /// session 3 on 5 October (app ended while recording, ended_at NULL),
    /// a data change without session from June and a connection record
    /// without session. 1.x wrote "…:SSZ" timestamps and never closed
    /// connection records.
    private func createV1Database(at url: URL) {
        withRawDatabase(at: url) { db in
            exec(db, """
                PRAGMA journal_mode=WAL;
                CREATE TABLE connection_history (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, endpoint_url TEXT NOT NULL, security_mode TEXT,
                    security_policy TEXT, username_hash TEXT, connected_at TEXT, disconnected_at TEXT, status TEXT);
                PRAGMA user_version = 2;
                CREATE TABLE events (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp TEXT NOT NULL, source_node_id TEXT NOT NULL,
                    event_type TEXT, message TEXT, severity INTEGER, fields TEXT,
                    created_at TEXT DEFAULT CURRENT_TIMESTAMP);
                CREATE TABLE data_changes (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp TEXT NOT NULL, node_id TEXT NOT NULL,
                    display_name TEXT, value TEXT, data_type TEXT, status_code INTEGER,
                    created_at TEXT DEFAULT CURRENT_TIMESTAMP);
                CREATE TABLE monitored_items_config (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, node_id TEXT NOT NULL UNIQUE, display_name TEXT,
                    sampling_interval REAL, queue_size INTEGER, enabled INTEGER DEFAULT 1);
                CREATE TABLE nodeset_imports (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, filename TEXT NOT NULL, namespace_uri TEXT,
                    node_count INTEGER, imported_at TEXT DEFAULT CURRENT_TIMESTAMP, content TEXT);
                CREATE TABLE method_calls (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp TEXT NOT NULL, method_node_id TEXT NOT NULL,
                    object_node_id TEXT, method_name TEXT, input_arguments TEXT, output_arguments TEXT,
                    status_code TEXT, succeeded INTEGER, created_at TEXT DEFAULT CURRENT_TIMESTAMP);
                CREATE TABLE sessions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, endpoint_url TEXT NOT NULL, started_at TEXT NOT NULL,
                    ended_at TEXT, name TEXT, notes TEXT);
                CREATE TABLE write_operations (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, session_id INTEGER, timestamp TEXT NOT NULL,
                    node_id TEXT NOT NULL, display_name TEXT, value TEXT, data_type TEXT, succeeded INTEGER, status TEXT);
                CREATE TABLE session_log (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, session_id INTEGER, timestamp TEXT NOT NULL,
                    category TEXT NOT NULL, message TEXT, details TEXT);
                ALTER TABLE events ADD COLUMN session_id INTEGER;
                ALTER TABLE data_changes ADD COLUMN session_id INTEGER;
                ALTER TABLE method_calls ADD COLUMN session_id INTEGER;
                ALTER TABLE connection_history ADD COLUMN session_id INTEGER;
                CREATE INDEX idx_events_timestamp ON events(timestamp);
                CREATE INDEX idx_events_session_time ON events(session_id, timestamp);
                CREATE INDEX idx_data_changes_session_time ON data_changes(session_id, timestamp);
                CREATE INDEX idx_method_calls_session_time ON method_calls(session_id, timestamp);
                CREATE INDEX idx_write_operations_session_time ON write_operations(session_id, timestamp);
                CREATE INDEX idx_session_log_session_time ON session_log(session_id, timestamp);
                CREATE INDEX idx_data_changes_timestamp ON data_changes(timestamp);
                CREATE INDEX idx_data_changes_node_id ON data_changes(node_id);
                CREATE INDEX idx_method_calls_timestamp ON method_calls(timestamp);
                """)
            exec(db, """
                INSERT INTO sessions (id, endpoint_url, started_at, ended_at, name, notes) VALUES
                    (1, 'opc.tcp://plc:4840', '2026-07-02T08:00:00Z', '2026-07-02T09:30:00Z', 'Commissioning', 'Line 1 FAT'),
                    (2, 'opc.tcp://plc:4840', '2026-10-01T10:00:00Z', '2026-10-01T10:20:00Z', NULL, NULL),
                    (3, 'opc.tcp://sim:4840', '2026-10-05T07:00:00Z', NULL, NULL, NULL);
                INSERT INTO data_changes (timestamp, node_id, display_name, value, data_type, status_code, session_id) VALUES
                    ('2026-07-02T08:10:00Z', 'ns=2;s=Pump', 'Pump', '1', 'Int32', 0, 1),
                    ('2026-10-01T10:05:00Z', 'ns=2;s=Pump', 'Pump', '2', 'Int32', 0, 2),
                    ('2026-10-05T07:15:00Z', 'ns=3;s=Sim', 'Sim', '3', 'Double', 0, 3),
                    ('2026-06-20T12:00:00Z', 'ns=2;s=Valve', 'Valve', '4', 'Int32', 0, NULL);
                INSERT INTO events (timestamp, source_node_id, event_type, message, severity, fields, session_id) VALUES
                    ('2026-07-02T08:20:00Z', 'i=2253', 'i=2041', 'Started', 500, '{}', 1);
                INSERT INTO session_log (session_id, timestamp, category, message, details) VALUES
                    (1, '2026-07-02T08:00:00Z', 'connection', 'Connected', NULL),
                    (3, '2026-10-05T07:00:00Z', 'connection', 'Connected', NULL);
                INSERT INTO connection_history (endpoint_url, security_mode, security_policy, username_hash, connected_at, status, session_id) VALUES
                    ('opc.tcp://plc:4840', 'None', 'none', NULL, '2026-07-02T08:00:00Z', 'connected', 1),
                    ('opc.tcp://plc:4840', 'None', 'none', NULL, '2026-10-01T10:00:00Z', 'connected', 2),
                    ('opc.tcp://sim:4840', 'None', 'none', NULL, '2026-10-05T07:00:00Z', 'connected', 3),
                    ('opc.tcp://plc:4840', 'None', 'none', NULL, '2026-06-20T11:00:00Z', 'connected', NULL);
                """)
        }
    }

    // Retention

    /// The first launch after the upgrade runs the scheduled maintenance:
    /// with no retention choice stored, the automatic cleanup is stored as
    /// off and every recording survives (the July session and the June row
    /// are past the 90-day default).
    func test_v1Database_firstLaunch_keepsEverythingAndStoresAutomaticOff() async {
        let url = makeDatabaseURL()
        createV1Database(at: url)
        let before = snapshot(of: url)
        let (settings, suite) = makeSettings()
        XCTAssertNil(settings.object(forKey: HistoryRetentionPolicy.Keys.automatic))

        let db = makeAppDatabase(at: url, settingsSuite: suite)
        await db.runScheduledMaintenance()
        await db.runScheduledMaintenance()
        await db.close()

        XCTAssertEqual(settings.object(forKey: HistoryRetentionPolicy.Keys.automatic) as? Bool, false)
        XCTAssertFalse(HistoryRetentionPolicy.load(from: settings).automatic)
        XCTAssertEqual(snapshot(of: url), before, "Nothing may be deleted by the upgrade")
        withRawDatabase(at: url) { db in
            XCTAssertEqual(text(db, "SELECT name FROM sessions WHERE id = 1"), "Commissioning")
            XCTAssertEqual(scalar(db, "SELECT COUNT(*) FROM data_changes WHERE session_id IS NULL"), 1)
            XCTAssertEqual(scalar(db, "PRAGMA user_version"), 4)
        }
    }

    /// A backup of a 1.x history restored into 2.0 keeps everything like
    /// the upgrade at launch: the restored copy is already migrated when it
    /// replaces the file, so the decision is taken from the backup itself.
    func test_restoringA1xBackup_keepsEverythingAndStoresAutomaticOff() async throws {
        let backup = makeDatabaseURL().deletingLastPathComponent().appending(path: "backup-1x.sqlite")
        createV1Database(at: backup)
        let url = makeDatabaseURL()
        let (settings, suite) = makeSettings()
        let db = makeAppDatabase(at: url, settingsSuite: suite)
        _ = await db.getConnectionHistory(limit: 1)
        XCTAssertNil(settings.object(forKey: HistoryRetentionPolicy.Keys.automatic), "A new install keeps the defaults")

        _ = try await db.restore(from: backup)
        XCTAssertEqual(settings.object(forKey: HistoryRetentionPolicy.Keys.automatic) as? Bool, false)

        await db.runScheduledMaintenance()
        let sessions = await db.getSessions()
        XCTAssertEqual(sessions.map(\.id).sorted(), [1, 2, 3], "Nothing restored may be deleted by the cleanup")
        let loose = await db.getDataChanges(filter: LocalHistoryFilter(nodeId: "ns=2;s=Valve"), before: nil, limit: 10)
        XCTAssertEqual(loose.count, 1, "The June row without session survives too")
    }

    /// Saving any retention setting stores the automatic choice too, so
    /// most users have it stored as on. Restoring a 1.x backup turns it off
    /// anyway (and says so), otherwise the next cleanup deletes the
    /// history the user just brought back.
    func test_restoringA1xBackup_turnsOffAStoredAutomaticCleanup() async throws {
        let backup = makeDatabaseURL().deletingLastPathComponent().appending(path: "backup-1x-chosen.sqlite")
        createV1Database(at: backup)
        let url = makeDatabaseURL()
        let (settings, suite) = makeSettings()
        HistoryRetentionPolicy(automatic: true, maxSizeMB: 512).save(to: settings)
        let db = makeAppDatabase(at: url, settingsSuite: suite)
        _ = await db.getConnectionHistory(limit: 1)
        XCTAssertTrue(HistoryRetentionPolicy.load(from: settings).automatic, "A new database leaves the choice alone")

        let result = try await db.restore(from: backup)
        XCTAssertTrue(result.automaticCleanupTurnedOff, "The user is told that the cleanup went off")
        let policy = HistoryRetentionPolicy.load(from: settings)
        XCTAssertFalse(policy.automatic)
        XCTAssertEqual(policy.maxSizeMB, 512, "Only the automatic switch changes")

        await db.runScheduledMaintenance()
        let sessions = await db.getSessions()
        XCTAssertEqual(sessions.map(\.id).sorted(), [1, 2, 3], "Nothing restored may be deleted by the cleanup")

        // Restoring it again with the cleanup already off reports nothing new.
        let again = try await db.restore(from: backup)
        XCTAssertFalse(again.automaticCleanupTurnedOff)
    }

    /// A 2.0 backup changes nothing about the retention choice.
    func test_restoringA2xBackup_keepsTheRetentionDefaults() async throws {
        let url = makeDatabaseURL()
        let (settings, suite) = makeSettings()
        let db = makeAppDatabase(at: url, settingsSuite: suite)
        _ = await db.getConnectionHistory(limit: 1)
        let backup = url.deletingLastPathComponent().appending(path: "backup-2x.sqlite")
        try await db.backupDatabase(to: backup)

        _ = try await db.restore(from: backup)
        XCTAssertNil(settings.object(forKey: HistoryRetentionPolicy.Keys.automatic))
    }

    /// A retention choice already stored is the user's and stays; the test
    /// data really is old enough for the cleanup to act on it.
    func test_v1Database_keepsAnExplicitRetentionChoice() async {
        let url = makeDatabaseURL()
        createV1Database(at: url)
        let (settings, suite) = makeSettings()
        settings.set(true, forKey: HistoryRetentionPolicy.Keys.automatic)

        let db = makeAppDatabase(at: url, settingsSuite: suite)
        _ = await db.getConnectionHistory(limit: 1)
        XCTAssertEqual(settings.object(forKey: HistoryRetentionPolicy.Keys.automatic) as? Bool, true)

        let result = await db.enforceRetention(HistoryRetentionPolicy.load(from: settings))
        XCTAssertEqual(result.sessionsDeleted, 1, "The July session is past the 90-day default")
    }

    /// A new install keeps the 2.0 defaults (automatic cleanup on).
    func test_newDatabase_keepsDefaultRetention() async {
        let url = makeDatabaseURL()
        let (settings, suite) = makeSettings()

        let db = makeAppDatabase(at: url, settingsSuite: suite)
        _ = await db.getConnectionHistory(limit: 1)
        await db.close()

        XCTAssertNil(settings.object(forKey: HistoryRetentionPolicy.Keys.automatic))
        XCTAssertTrue(HistoryRetentionPolicy.load(from: settings).automatic)
    }

    func test_keepEverythingAfterUpgrade_onlyFillsAMissingChoice() {
        let empty = isolatedDefaults()
        HistoryRetentionPolicy.keepEverythingAfterUpgrade(in: empty)
        XCTAssertFalse(HistoryRetentionPolicy.load(from: empty).automatic)

        let chosen = isolatedDefaults()
        chosen.set(true, forKey: HistoryRetentionPolicy.Keys.automatic)
        HistoryRetentionPolicy.keepEverythingAfterUpgrade(in: chosen)
        XCTAssertTrue(HistoryRetentionPolicy.load(from: chosen).automatic)
    }

    // Connection records and timestamps

    /// Records of sessions that ended end with them; the others keep an
    /// unknown outcome. None is reported as "interrupted (app ended)".
    func test_v1Database_connectionRecordsAreNotRelabelledInterrupted() async {
        let url = makeDatabaseURL()
        createV1Database(at: url)

        let db = makeAppDatabase(at: url, settingsSuite: makeSettings().name)
        let history = await db.getConnectionHistory(limit: 10)
        await db.close()

        XCTAssertEqual(history.count, 4)
        XCTAssertFalse(history.contains { $0.status == "interrupted" })
        withRawDatabase(at: url) { db in
            XCTAssertEqual(scalar(db, "SELECT COUNT(*) FROM connection_history WHERE status = 'interrupted'"), 0)
            XCTAssertEqual(text(db, "SELECT status FROM connection_history WHERE session_id = 1"), "ended")
            XCTAssertEqual(text(db, "SELECT disconnected_at FROM connection_history WHERE session_id = 1"),
                           "2026-07-02T09:30:00.000Z")
            XCTAssertEqual(text(db, "SELECT status FROM connection_history WHERE session_id = 2"), "ended")
            XCTAssertEqual(text(db, "SELECT disconnected_at FROM connection_history WHERE session_id = 2"),
                           "2026-10-01T10:20:00.000Z")
            XCTAssertEqual(text(db, "SELECT status FROM connection_history WHERE session_id = 3"), "unknown")
            XCTAssertEqual(text(db, "SELECT status FROM connection_history WHERE session_id IS NULL"), "unknown")
            XCTAssertEqual(scalar(db, "SELECT COUNT(*) FROM connection_history WHERE session_id = 3 AND disconnected_at IS NULL"), 1)
        }
    }

    /// The session the app ended during is closed at its last activity, in
    /// the millisecond format like every other timestamp after the upgrade.
    func test_v1Database_crashedSessionEndsInMillisecondFormat() async {
        let url = makeDatabaseURL()
        createV1Database(at: url)

        let db = makeAppDatabase(at: url, settingsSuite: makeSettings().name)
        _ = await db.getConnectionHistory(limit: 1)
        await db.close()

        withRawDatabase(at: url) { db in
            XCTAssertEqual(text(db, "SELECT ended_at FROM sessions WHERE id = 3"), "2026-10-05T07:15:00.000Z")
            XCTAssertEqual(scalar(db, "SELECT interrupted FROM sessions WHERE id = 3"), 1)
            XCTAssertEqual(scalar(db, "SELECT interrupted FROM sessions WHERE id = 1"), 0)
            XCTAssertEqual(scalar(db, "SELECT COUNT(*) FROM sessions WHERE length(ended_at) = 20"), 0)
        }
    }
}
