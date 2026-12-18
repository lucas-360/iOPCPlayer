//
//  DatabaseManager.swift
//  OPC_player
//
//  Local SQLite database for persistent storage of events, data changes, and configuration
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import SQLite3
import os.log
import CommonCrypto
import Synchronization

// SQLITE_TRANSIENT forces SQLite to copy string data immediately,
// preventing use-after-free when Swift String temporaries are deallocated.
// An immutable @convention(c) function pointer is Sendable, so no
// nonisolated(unsafe) is needed.
private nonisolated let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private nonisolated let dbLogger = Logger(subsystem: "com.LucasAapps.iOPCPlayer", category: "Database")

/// Actor-isolated database manager for thread-safe SQLite operations
actor DatabaseManager {
    /// Who uses the file: the app database runs retention and alerts the
    /// user; an archive is a private copy of a backup that is only viewed.
    nonisolated enum Role: Sendable { case app, standalone, archive }

    /// App database in Application Support. Tests must not use this instance
    /// (it is the same sandbox container as the installed app); they create
    /// their own via `init(databaseURL:)` with a temporary file.
    static let shared = DatabaseManager(databaseURL: DatabaseManager.defaultDatabaseURL, role: .app)

    /// `<Application Support>/OPC_player/opcua_data.sqlite`.
    static var defaultDatabaseURL: URL {
        URL.applicationSupportDirectory
            .appending(path: "OPC_player", directoryHint: .isDirectory)
            .appending(path: "opcua_data.sqlite", directoryHint: .notDirectory)
    }

    /// Only touched on the actor; the isolated deinit closes it there too.
    private var db: OpaquePointer?
    private let dbPath: String
    nonisolated let databaseURL: URL
    nonisolated let role: Role
    /// Local wall clock for session, write and log times (injectable for tests).
    private let clock: @Sendable () -> Date
    /// Where the retention policy lives: the app's defaults, or the suite
    /// named at init (tests). Created here, so no defaults object crosses
    /// into the actor.
    private let settings: UserDefaults
    private var isInitialized = false
    private var openError: DatabaseError?
    private var didCloseInterruptedRecords = false

    /// Open recording sessions; several server connections record in parallel.
    private(set) var activeSessionIds: Set<Int64> = []
    /// Row counts of the open sessions, kept here so the live session list
    /// never counts a growing table.
    private var liveCounts: [Int64: SessionCounts] = [:]

    private var health = DatabaseHealth()
    private var lastDiskCheck: Date?
    private var minFreeDiskBytesOverride: Int64?
    private var lastAlertAt: [String: Date] = [:]

    /// Set while a full rebuild or restore owns the file; writes wait.
    private var exclusiveMaintenance = false
    private var maintenanceWaiters: [CheckedContinuation<Void, Never>] = []
    private var isPurging = false
    /// Session deletes that are between two of their batches; a restore or
    /// rebuild waits until none is left.
    private var destructiveOpsInFlight = 0
    /// Bumped when a restore replaces the file. A cleanup, delete or export
    /// suspended between two batches stops when it changed, instead of
    /// going on with ids of the previous history.
    private var fileGeneration = 0
    /// Connection records opened in this run and not closed yet. Their ids
    /// would hit unrelated records of a restored history, and their
    /// disconnect would wait for a rebuild, so both are refused meanwhile.
    private var openConnectionRecords: Set<Int64> = []
    /// Stops a long read when the view that asked for it no longer waits.
    private let readInterrupter = ReadInterrupter()
    private var maintenanceTask: Task<Void, Never>?
    private var batchesSinceCheckpoint = 0

    private static let currentSchemaVersion: Int32 = 4
    /// Rows per delete/convert batch; each batch is its own short transaction.
    private static let batchSize = 20_000

    /// Database at an explicit file URL (tests: a per-test temporary file).
    /// The parent directory is created if needed; the file opens lazily.
    init(databaseURL: URL, role: Role = .standalone, settingsSuite: String? = nil,
         now: @escaping @Sendable () -> Date = { Date() }) {
        let folder = databaseURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            dbLogger.error("Cannot create database folder: \(error.localizedDescription, privacy: .public)")
        }
        dbPath = databaseURL.path(percentEncoded: false)
        self.databaseURL = databaseURL
        self.role = role
        settings = settingsSuite.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        clock = now
    }

    /// Close the handle; the next operation reopens it. Lets tests delete
    /// their temporary database files deterministically.
    func close() {
        if db != nil {
            rollbackDanglingTransaction()
            sqlite3_close(db)
            db = nil
        }
        isInitialized = false
    }

    /// Runs on the actor's executor, so the handle is never closed while an
    /// operation still uses it and needs no unsafe escape hatch.
    isolated deinit {
        sqlite3_close(db)
    }

    // Database Setup

    /// Ensures the database is initialized before any operation.
    @discardableResult
    private func ensureInitialized() -> Bool {
        if isInitialized { return true }
        guard openDatabase() else { return false }

        let version = userVersion()
        if role == .archive {
            if version > Self.currentSchemaVersion {
                return failOpen(.incompatibleVersion(version))
            }
            guard ["sessions", "data_changes", "events", "connection_history"].contains(where: { tableExists($0) }) else {
                return failOpen(.notAHistoryDatabase)
            }
        }
        // Recordings from before schema v3 come from 1.x, which deleted
        // history only on request. Decided before the migration, so a failed
        // migration still leaves the automatic cleanup off.
        if role == .app, version < 3,
           ["sessions", "data_changes", "events", "connection_history"].contains(where: { tableExists($0) }) {
            HistoryRetentionPolicy.keepEverythingAfterUpgrade(in: settings)
        }
        if version < 2 { migrateToV2() }
        createTables()
        if version < 3 {
            migrateToV3()
        } else if version < 4 {
            // v4 only adds columns and indexes (createTables).
            execute("PRAGMA user_version = 4")
        }
        closeInterruptedRecords()
        isInitialized = true
        openError = nil
        startMaintenanceIfNeeded()
        return true
    }

    private func failOpen(_ error: DatabaseError) -> Bool {
        openError = error
        sqlite3_close(db)
        db = nil
        return false
    }

    @discardableResult
    private func openDatabase() -> Bool {
        // Close any handle left by a previous failed attempt before reopening, so
        // a retry can't leak it (sqlite3_open allocates a handle even on failure).
        if db != nil {
            sqlite3_close(db)
            db = nil
        }
        if sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) != SQLITE_OK {
            let message = String(cString: sqlite3_errmsg(db))
            dbLogger.error("Error opening database: \(message, privacy: .public)")
            return failOpen(.notOpen(message))
        }
        // Not a database (e.g. a random file picked as backup): fails here.
        var stmt: OpaquePointer?
        let probe = sqlite3_prepare_v2(db, "SELECT count(*) FROM sqlite_master", -1, &stmt, nil)
        let probeStep = probe == SQLITE_OK ? sqlite3_step(stmt) : probe
        sqlite3_finalize(stmt)
        guard probeStep == SQLITE_ROW else {
            return failOpen(DatabaseError(code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db))))
        }

        sqlite3_busy_timeout(db, 5000)
        // Only effective for a new file (before the first table); existing
        // files switch on their first full rebuild (Optimize).
        execute("PRAGMA auto_vacuum=INCREMENTAL")
        execute("PRAGMA journal_mode=WAL")
        execute("PRAGMA synchronous=NORMAL")
        execute("PRAGMA cache_size=10000")
        // Keeps the -wal file from staying at its peak size after a cleanup.
        execute("PRAGMA journal_size_limit=67108864")
        return true
    }

    private func userVersion() -> Int32 {
        Int32(truncatingIfNeeded: queryInt("PRAGMA user_version") ?? 0)
    }

    /// 1 -> 2: drop the plaintext `username` column from connection_history
    /// via a table rebuild. Every step is checked; any failure rolls back so
    /// we never DROP the legacy table without a committed copy.
    private func migrateToV2() {
        guard execute("BEGIN IMMEDIATE") else { return }

        var ok = execute("""
            CREATE TABLE IF NOT EXISTS connection_history_v2 (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                endpoint_url TEXT NOT NULL,
                security_mode TEXT,
                security_policy TEXT,
                username_hash TEXT,
                connected_at TEXT,
                disconnected_at TEXT,
                status TEXT
            )
        """)

        // Copy legacy rows (minus the plaintext username) only if the old
        // table exists — avoids a spurious "no such table" on fresh installs
        // — and DROP it only after the copy succeeded.
        if ok && tableExists("connection_history") {
            ok = execute("""
                INSERT INTO connection_history_v2
                    (id, endpoint_url, security_mode, security_policy, connected_at, disconnected_at, status)
                SELECT id, endpoint_url, security_mode, security_policy, connected_at, disconnected_at, status
                FROM connection_history
            """)
            if ok { ok = execute("DROP TABLE connection_history") }
        }

        if ok { ok = execute("ALTER TABLE connection_history_v2 RENAME TO connection_history") }
        if ok { ok = execute("PRAGMA user_version = 2") }

        if ok {
            if !execute("COMMIT") { rollbackDanglingTransaction() }
        } else {
            dbLogger.error("Schema migration to v2 failed; rolling back")
            execute("ROLLBACK")
        }
    }

    /// 2 -> 3: millisecond timestamps. The small tables (sessions,
    /// connection_history) are converted here; the recording tables can hold
    /// millions of rows and are converted in bounded batches by the
    /// maintenance task (`migrateLegacyTimestamps`), readers parse both forms.
    private func migrateToV3() {
        guard execute("BEGIN IMMEDIATE") else { return }
        var ok = true
        for (table, column) in [("sessions", "started_at"), ("sessions", "ended_at"),
                                ("connection_history", "connected_at"), ("connection_history", "disconnected_at")]
        where ok {
            ok = execute(Self.legacyTimestampUpdate(table: table, column: column, idRange: false))
        }
        // 1.x never closed connection records. Those of a session that ended
        // end with it; the others keep an unknown outcome instead of being
        // reported as interrupted by the startup cleanup.
        if ok {
            ok = execute("""
                UPDATE connection_history SET status = 'ended',
                    disconnected_at = (SELECT ended_at FROM sessions WHERE sessions.id = connection_history.session_id)
                WHERE disconnected_at IS NULL AND status = 'connected'
                    AND (SELECT ended_at FROM sessions WHERE sessions.id = connection_history.session_id) IS NOT NULL
            """)
        }
        if ok {
            ok = execute("""
                UPDATE connection_history SET status = 'unknown'
                WHERE disconnected_at IS NULL AND (status IS NULL OR status = 'connected')
            """)
        }
        // Unused since 2.0 (monitored items are restored from the server session).
        if ok { ok = execute("DROP TABLE IF EXISTS monitored_items_config") }
        for table in SessionTable.recordingTables where ok {
            ok = execute("""
                INSERT OR REPLACE INTO meta (key, value)
                SELECT 'legacy_ts.\(table.rawValue)', '0/' || IFNULL(MAX(id), 0) FROM \(table.rawValue)
            """)
        }
        if ok { ok = execute("PRAGMA user_version = \(Self.currentSchemaVersion)") }
        if ok {
            if !execute("COMMIT") { rollbackDanglingTransaction() }
        } else {
            dbLogger.error("Schema migration to v3 failed; rolling back")
            execute("ROLLBACK")
        }
    }

    /// "…:30Z" -> "…:30.000Z" (the only legacy form ISO8601DateFormatter wrote).
    private static func legacyTimestampUpdate(table: String, column: String, idRange: Bool) -> String {
        """
        UPDATE \(table) SET \(column) = substr(\(column), 1, 19) || '.000Z'
        WHERE length(\(column)) = 20 AND substr(\(column), 20, 1) = 'Z'\(idRange ? " AND id > ?1 AND id <= ?2" : "")
        """
    }

    private func createTables() {
        // Events table
        execute("""
            CREATE TABLE IF NOT EXISTS events (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                timestamp TEXT NOT NULL,
                source_node_id TEXT NOT NULL,
                event_type TEXT,
                message TEXT,
                severity INTEGER,
                fields TEXT,
                created_at TEXT DEFAULT CURRENT_TIMESTAMP
            )
        """)

        // Data changes table
        execute("""
            CREATE TABLE IF NOT EXISTS data_changes (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                timestamp TEXT NOT NULL,
                node_id TEXT NOT NULL,
                display_name TEXT,
                value TEXT,
                data_type TEXT,
                status_code INTEGER,
                created_at TEXT DEFAULT CURRENT_TIMESTAMP
            )
        """)

        // Connection history table — username column was removed in schema v2.
        // For pseudonymized statistics we keep an unsalted SHA256 hash of the
        // username (one-way, but common names are guessable via rainbow tables;
        // acceptable for the local sandboxed DB). Plaintext credentials live in
        // the Keychain.
        execute("""
            CREATE TABLE IF NOT EXISTS connection_history (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                endpoint_url TEXT NOT NULL,
                security_mode TEXT,
                security_policy TEXT,
                username_hash TEXT,
                connected_at TEXT,
                disconnected_at TEXT,
                status TEXT
            )
        """)

        // NodeSet imports
        execute("""
            CREATE TABLE IF NOT EXISTS nodeset_imports (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                filename TEXT NOT NULL,
                namespace_uri TEXT,
                node_count INTEGER,
                imported_at TEXT DEFAULT CURRENT_TIMESTAMP,
                content TEXT
            )
        """)

        // Method-call log: every Call service invocation with its
        // arguments, results and outcome.
        execute("""
            CREATE TABLE IF NOT EXISTS method_calls (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                timestamp TEXT NOT NULL,
                method_node_id TEXT NOT NULL,
                object_node_id TEXT,
                method_name TEXT,
                input_arguments TEXT,
                output_arguments TEXT,
                status_code TEXT,
                succeeded INTEGER,
                created_at TEXT DEFAULT CURRENT_TIMESTAMP
            )
        """)

        // Sessions group everything logged between connect and disconnect.
        // The *_count columns cache the row counts of a closed session (NULL =
        // not counted yet), so the session list never counts large tables.
        execute("""
            CREATE TABLE IF NOT EXISTS sessions (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                endpoint_url TEXT NOT NULL,
                started_at TEXT NOT NULL,
                ended_at TEXT,
                name TEXT,
                notes TEXT
            )
        """)

        execute("""
            CREATE TABLE IF NOT EXISTS write_operations (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id INTEGER,
                timestamp TEXT NOT NULL,
                node_id TEXT NOT NULL,
                display_name TEXT,
                value TEXT,
                data_type TEXT,
                succeeded INTEGER,
                status TEXT
            )
        """)

        // Connection state changes, errors, subscription changes.
        execute("""
            CREATE TABLE IF NOT EXISTS session_log (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id INTEGER,
                timestamp TEXT NOT NULL,
                category TEXT NOT NULL,
                message TEXT,
                details TEXT
            )
        """)

        // Small key/value store for migration progress.
        execute("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT)")

        for table in ["events", "data_changes", "method_calls", "connection_history"] {
            addColumnIfMissing(table: table, column: "session_id", type: "INTEGER")
        }
        for table in SessionTable.allCases where table != .connections {
            addColumnIfMissing(table: "sessions", column: table.countColumn, type: "INTEGER")
        }
        // 1 = closed at startup after the app ended while recording.
        addColumnIfMissing(table: "sessions", column: "interrupted", type: "INTEGER DEFAULT 0")
        // v4: local receive time (ms) of notifications, so lists and timelines
        // follow the order of arrival even when a server clock is off; the
        // DataValue's source and server timestamps separately. Rows of older
        // versions have NULL here and fall back to `timestamp`.
        addColumnIfMissing(table: "data_changes", column: "received_at", type: "TEXT")
        addColumnIfMissing(table: "data_changes", column: "source_timestamp", type: "TEXT")
        addColumnIfMissing(table: "data_changes", column: "server_timestamp", type: "TEXT")
        addColumnIfMissing(table: "events", column: "received_at", type: "TEXT")

        execute("CREATE INDEX IF NOT EXISTS idx_events_timestamp ON events(timestamp)")
        // (session_id, timestamp): counts per session and newest-first timelines.
        for table in SessionTable.allCases where table != .connections {
            execute("CREATE INDEX IF NOT EXISTS idx_\(table.rawValue)_session_time ON \(table.rawValue)(session_id, timestamp)")
        }
        execute("CREATE INDEX IF NOT EXISTS idx_connection_history_session ON connection_history(session_id)")
        // Session timelines sort data changes and events by receive time.
        for table in [SessionTable.dataChanges, .events] {
            execute("CREATE INDEX IF NOT EXISTS idx_\(table.rawValue)_session_received ON \(table.rawValue)(session_id, \(table.timelineTimeColumn))")
        }
        execute("CREATE INDEX IF NOT EXISTS idx_data_changes_timestamp ON data_changes(timestamp)")
        // Recorded history of one node (Local DB tab, node history chart).
        execute("CREATE INDEX IF NOT EXISTS idx_data_changes_node_id ON data_changes(node_id)")
        execute("CREATE INDEX IF NOT EXISTS idx_method_calls_timestamp ON method_calls(timestamp)")
        execute("CREATE INDEX IF NOT EXISTS idx_write_operations_timestamp ON write_operations(timestamp)")
        execute("CREATE INDEX IF NOT EXISTS idx_session_log_timestamp ON session_log(timestamp)")
        execute("CREATE INDEX IF NOT EXISTS idx_sessions_started ON sessions(started_at)")
    }

    /// Records left open when the app ended while connected/recording are
    /// closed once per launch: sessions end at their last local activity and
    /// are marked interrupted, connection rows get status "interrupted".
    private func closeInterruptedRecords() {
        guard !didCloseInterruptedRecords, role != .archive else { return }
        didCloseInterruptedRecords = true
        let active = activeSessionIds.map(String.init).joined(separator: ",")
        let notActive = active.isEmpty ? "" : " AND id NOT IN (\(active))"
        let now = HistoryTimestamp.string(from: clock())
        executeWrite("""
            UPDATE sessions SET interrupted = 1, ended_at = MIN(?1, MAX(started_at,
                IFNULL((SELECT MAX(timestamp) FROM session_log WHERE session_id = sessions.id), ''),
                IFNULL((SELECT MAX(timestamp) FROM write_operations WHERE session_id = sessions.id), ''),
                IFNULL((SELECT MAX(\(SessionTable.dataChanges.timelineTimeColumn)) FROM data_changes WHERE session_id = sessions.id), ''),
                IFNULL((SELECT MAX(\(SessionTable.events.timelineTimeColumn)) FROM events WHERE session_id = sessions.id), '')))
            WHERE ended_at IS NULL\(notActive)
        """, [.text(now)])
        // The recording tables may still hold second-precision times from
        // 1.x (converted later in batches); the end time follows the
        // millisecond form right away.
        executeWrite(Self.legacyTimestampUpdate(table: "sessions", column: "ended_at", idRange: false))
        let notActiveSession = active.isEmpty ? "" : " AND (session_id IS NULL OR session_id NOT IN (\(active)))"
        executeWrite("""
            UPDATE connection_history SET status = 'interrupted'
            WHERE disconnected_at IS NULL AND (status IS NULL OR status = 'connected')\(notActiveSession)
        """)
    }

    // Low-level helpers

    nonisolated private enum SQLValue {
        case text(String)
        case int(Int64)
        case null
    }

    private func bind(_ stmt: OpaquePointer?, _ values: [SQLValue]) {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .text(let text): sqlite3_bind_text(stmt, index, text, -1, SQLITE_TRANSIENT)
            case .int(let number): sqlite3_bind_int64(stmt, index, number)
            case .null: sqlite3_bind_null(stmt, index)
            }
        }
    }

    @discardableResult
    private func execute(_ sql: String) -> Bool {
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &error)
        if rc != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            dbLogger.error("SQL Error: \(message, privacy: .public)")
            sqlite3_free(error)
            return false
        }
        return true
    }

    /// Prepare `sql`, bind `values`, run one step and finalize. Failures are
    /// logged and recorded in `health`, so silent write failures (lock, disk
    /// full, constraint) become visible.
    @discardableResult
    private func executeWrite(_ sql: String, _ values: [SQLValue] = []) -> Bool {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            noteWriteFailure(sqlite3_errcode(db))
            return false
        }
        bind(stmt, values)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            noteWriteFailure(rc)
            return false
        }
        return true
    }

    private func queryInt(_ sql: String, _ values: [SQLValue] = []) -> Int64? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        bind(stmt, values)
        guard sqlite3_step(stmt) == SQLITE_ROW, sqlite3_column_type(stmt, 0) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, 0)
    }

    private func queryText(_ sql: String, _ values: [SQLValue] = []) -> String? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        bind(stmt, values)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Self.text(stmt, 0)
    }

    /// Rows of a SELECT, mapped while the statement is open.
    private func query<T>(_ sql: String, _ values: [SQLValue] = [], _ map: (OpaquePointer?) -> T) -> [T] {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            if sqlite3_errcode(db) != SQLITE_INTERRUPT {
                dbLogger.error("query prepare failed: \(String(cString: sqlite3_errmsg(self.db)), privacy: .public)")
            }
            return []
        }
        bind(stmt, values)
        var rows: [T] = []
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW {
            rows.append(map(stmt))
            rc = sqlite3_step(stmt)
        }
        if rc == SQLITE_INTERRUPT {
            dbLogger.debug("read stopped: nobody waits for its result")
        }
        return rows
    }

    private static func text(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        sqlite3_column_text(stmt, index).map { String(cString: $0) }
    }

    private static func int(_ stmt: OpaquePointer?, _ index: Int32) -> Int64? {
        sqlite3_column_type(stmt, index) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, index)
    }

    /// Runs `body` inside BEGIN IMMEDIATE … COMMIT. Any failure (also of the
    /// COMMIT itself, e.g. disk full) rolls back, so a transaction never stays
    /// open and swallows every later insert. `body` must not suspend.
    private func inTransaction(_ body: () -> Bool) -> Bool {
        rollbackDanglingTransaction()
        guard execute("BEGIN IMMEDIATE") else {
            noteWriteFailure(sqlite3_errcode(db))
            return false
        }
        guard body() else {
            rollbackDanglingTransaction()
            return false
        }
        guard execute("COMMIT") else {
            noteWriteFailure(sqlite3_errcode(db))
            rollbackDanglingTransaction()
            return false
        }
        return true
    }

    /// After SQLITE_FULL/IOERR SQLite may leave a transaction open; roll it back.
    private func rollbackDanglingTransaction() {
        guard db != nil, sqlite3_get_autocommit(db) == 0 else { return }
        dbLogger.error("Rolling back an open transaction")
        execute("ROLLBACK")
    }

    /// Additive migration; table/column names are compile-time constants.
    private func addColumnIfMissing(table: String, column: String, type: String) {
        let columns = query("PRAGMA table_info(\(table))") { Self.text($0, 1) ?? "" }
        guard !columns.contains(column) else { return }
        execute("ALTER TABLE \(table) ADD COLUMN \(column) \(type)")
    }

    private func sessionValue(_ session: Int64?) -> SQLValue {
        session.map { .int($0) } ?? .null
    }

    /// True if a table with the given name exists in the current database.
    private func tableExists(_ name: String) -> Bool {
        queryInt("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", [.text(name)]) != nil
    }

    private func metaValue(_ key: String) -> String? {
        queryText("SELECT value FROM meta WHERE key = ?", [.text(key)])
    }

    // Health and alerts

    private func noteWriteFailure(_ rc: Int32) {
        let error = DatabaseError(code: rc, message: String(cString: sqlite3_errmsg(db)))
        dbLogger.error("write failed (\(rc)): \(error.localizedDescription, privacy: .public)")
        health.lastError = error
        health.lastErrorAt = Date()
        health.consecutiveFailures += 1
        alert("write-failure", title: String(localized: "History recording failed"),
              message: error.localizedDescription, isError: true)
    }

    private func noteWriteSuccess() {
        if health.consecutiveFailures > 0 { health.consecutiveFailures = 0 }
    }

    /// Write problems for the history views (banner, toasts).
    func currentHealth() -> DatabaseHealth {
        if role == .app { _ = recordingAllowed() }
        return health
    }

    /// Below this free space data changes and events are not stored; nil
    /// restores the policy value (app database) or "off" (tests).
    func setMinimumFreeDiskSpace(bytes: Int64?) {
        minFreeDiskBytesOverride = bytes
        lastDiskCheck = nil
    }

    /// High-volume recording pauses while the volume is almost full, so the
    /// history never fills the disk of the Mac. Checked at most every 30 s.
    private func recordingAllowed() -> Bool {
        let now = Date()
        if let last = lastDiskCheck, now.timeIntervalSince(last) < 30 {
            return !health.recordingPausedForDiskSpace
        }
        lastDiskCheck = now
        let threshold = minFreeDiskBytesOverride ?? (role == .app ? HistoryRetentionPolicy.load(from: settings).minFreeDiskBytes : 0)
        guard threshold > 0, let available = availableDiskBytes() else {
            health.recordingPausedForDiskSpace = false
            return true
        }
        health.availableDiskBytes = available
        let wasPaused = health.recordingPausedForDiskSpace
        // Hysteresis: resume only with some headroom above the threshold.
        let headroom = min(threshold / 4, 512 * 1_048_576)
        let resumeAt = threshold > Int64.max - headroom ? Int64.max : threshold + headroom
        if !wasPaused && available < threshold {
            health.recordingPausedForDiskSpace = true
            let free = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
            alert("disk-space", title: String(localized: "History recording paused"),
                  message: String(localized: "Only \(free) of disk space is free. Data changes and events are not stored until space is freed."),
                  isError: true)
        } else if wasPaused && available >= resumeAt {
            health.recordingPausedForDiskSpace = false
            alert("disk-space-ok", title: String(localized: "History recording resumed"),
                  message: String(localized: "Enough disk space is free again."), isError: false)
        }
        return !health.recordingPausedForDiskSpace
    }

    private func availableDiskBytes() -> Int64? {
        let folder = databaseURL.deletingLastPathComponent()
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// Throttled toast for the app database only (tests stay silent).
    private func alert(_ key: String, title: String, message: String, isError: Bool) {
        guard role == .app else { return }
        let now = Date()
        if let last = lastAlertAt[key], now.timeIntervalSince(last) < 120 { return }
        lastAlertAt[key] = now
        Task { @MainActor in
            if isError {
                ToastManager.shared.error(title, message: message)
            } else {
                ToastManager.shared.info(title, message: message)
            }
        }
    }

    // Exclusive maintenance gate

    /// Writes wait here while a rebuild or restore owns the database file.
    private func awaitMaintenanceGate() async {
        while exclusiveMaintenance {
            await withCheckedContinuation { maintenanceWaiters.append($0) }
        }
    }

    private func beginExclusiveMaintenance() -> Bool {
        guard !exclusiveMaintenance else { return false }
        exclusiveMaintenance = true
        return true
    }

    private func endExclusiveMaintenance() {
        exclusiveMaintenance = false
        let waiters = maintenanceWaiters
        maintenanceWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Common start of every public write.
    private func prepareWrite() async -> Bool {
        await awaitMaintenanceGate()
        guard role != .archive else { return false }
        return ensureInitialized()
    }

    /// A connection made while a rebuild owns the file is not recorded:
    /// waiting here would hold up its disconnect for the whole rebuild.
    private func refuseRecordingWhileExclusive() -> Bool {
        guard exclusiveMaintenance else { return false }
        alert("recording-deferred", title: String(localized: "Connection not recorded"),
              message: String(localized: "The history database is being optimized. To record this connection, turn recording off and on again, or reconnect, when it has finished."),
              isError: false)
        return true
    }

    /// A write or method call outside any recorded session while a rebuild
    /// owns the file is not logged: the caller awaits the log entry, so
    /// waiting at the gate would hold up the write or call itself for the
    /// whole rebuild. (No session can record during a rebuild.)
    private func skipUnrecordedWhileExclusive(_ session: Int64?) -> Bool {
        exclusiveMaintenance && session == nil
    }

    /// Restore and rebuild replace or rewrite the whole file: refused while
    /// anything records, a recorded connection is open, or a cleanup or
    /// session delete is between two of its batches.
    /// A cleanup or session delete is between two of its batches; restore
    /// and rebuild are refused until it has finished.
    var isCleanupRunning: Bool { isPurging || destructiveOpsInFlight > 0 }

    private func checkWholeFileAccess() throws(DatabaseError) {
        guard activeSessionIds.isEmpty else { throw .recordingActive }
        guard openConnectionRecords.isEmpty else { throw .connectionOpen }
        guard !isPurging, destructiveOpsInFlight == 0, !exclusiveMaintenance else { throw .busy }
    }

    /// Runs a read so that cancelling the calling task stops it inside
    /// SQLite (a search over a long session, a COUNT over a large table).
    /// Recording shares this connection and would otherwise wait for a
    /// result nobody uses any more. A task cancelled before the read starts
    /// gets `empty` without touching the database.
    private func interruptible<T>(empty: T, _ read: () -> T) async -> T {
        guard !Task.isCancelled else { return empty }
        guard ensureInitialized() else { return read() }
        let interrupter = readInterrupter
        let token = interrupter.begin(db)
        defer { interrupter.end(token) }
        return await withTaskCancellationHandler {
            read()
        } onCancel: {
            interrupter.interrupt(token)
        }
    }

    // Counts

    nonisolated private struct SessionCounts {
        var values: [SessionTable: Int] = [:]
        subscript(_ table: SessionTable) -> Int {
            get { values[table] ?? 0 }
            set { values[table] = newValue }
        }
    }

    /// Adds `delta` to the row count of `session` (live counter while open;
    /// cached column for a late batch that arrives after the session closed).
    private func bumpCount(_ session: Int64?, _ table: SessionTable, by delta: Int) {
        guard let session, delta != 0, table != .connections else { return }
        if liveCounts[session] != nil {
            liveCounts[session]?[table] += delta
        } else {
            let column = table.countColumn
            executeWrite("UPDATE sessions SET \(column) = MAX(0, \(column) + ?1) WHERE id = ?2 AND \(column) IS NOT NULL",
                         [.int(Int64(delta)), .int(session)])
        }
    }

    private func countRows(of session: Int64) -> SessionCounts {
        var counts = SessionCounts()
        for table in SessionTable.allCases where table != .connections {
            counts[table] = Int(queryInt("SELECT COUNT(*) FROM \(table.rawValue) WHERE session_id = ?", [.int(session)]) ?? 0)
        }
        return counts
    }

    // Event Operations

    /// Events of one notification batch in one transaction.
    @MainActor
    @discardableResult
    func saveEvents(_ events: [OPCUAEvent], session: Int64? = nil,
                    describe: (VariantValue) -> String = { $0.description }) async -> Bool {
        let rows = events.map { event -> StoredEventRow in
            let fields = event.fields.mapValues { describe($0.typedValue) }
            let json = (try? JSONSerialization.data(withJSONObject: fields))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return StoredEventRow(timestamp: event.timestamp, sourceNodeId: event.sourceNode.toString(),
                            eventType: event.eventType, message: event.message,
                            severity: Int(event.severity), fieldsJson: json)
        }
        return await saveEventRows(rows, session: session)
    }

    @discardableResult
    func saveEventRows(_ rows: [StoredEventRow], session: Int64?) async -> Bool {
        guard !rows.isEmpty else { return true }
        guard await prepareWrite() else { return false }
        guard recordingAllowed() else {
            health.droppedRows += rows.count
            return false
        }
        let sql = """
            INSERT INTO events (timestamp, source_node_id, event_type, message, severity, fields, session_id, received_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        """
        let received = SQLValue.text(HistoryTimestamp.string(from: clock()))
        let ok = insertBatch(sql, rows) { row in
            [.text(HistoryTimestamp.string(from: row.timestamp)), .text(row.sourceNodeId), .text(row.eventType),
             .text(row.message), .int(Int64(row.severity)), .text(row.fieldsJson), sessionValue(session), received]
        }
        if ok {
            noteWriteSuccess()
            bumpCount(session, .events, by: rows.count)
        }
        return ok
    }

    /// One prepared statement, reset per row, all rows in one transaction.
    private func insertBatch<Row>(_ sql: String, _ rows: [Row], values: (Row) -> [SQLValue]) -> Bool {
        inTransaction {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                noteWriteFailure(sqlite3_errcode(db))
                return false
            }
            for row in rows {
                bind(stmt, values(row))
                let rc = sqlite3_step(stmt)
                guard rc == SQLITE_DONE else {
                    noteWriteFailure(rc)
                    return false
                }
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
            }
            return true
        }
    }

    func getRecentEvents(limit: Int = 100) async -> [StoredEvent] {
        await getEvents(filter: LocalHistoryFilter(), before: nil, limit: limit)
    }

    /// Cancelling the calling task stops the query (see `interruptible`).
    func getEvents(filter: LocalHistoryFilter, before: LocalHistoryCursor?, limit: Int) async -> [StoredEvent] {
        await interruptible(empty: []) { eventRows(filter: filter, before: before, limit: limit) }
    }

    private func eventRows(filter: LocalHistoryFilter, before: LocalHistoryCursor?, limit: Int) -> [StoredEvent] {
        guard ensureInitialized() else { return [] }
        let (whereSQL, values) = localWhere(alias: "e", nodeColumn: "source_node_id", filter: filter, before: before,
                                            searchColumns: ["e.source_node_id", "e.event_type", "e.message"])
        let sql = """
            SELECT e.id, e.timestamp, e.source_node_id, e.event_type, e.message, e.severity, s.endpoint_url, e.session_id,
                   e.received_at
            FROM events e LEFT JOIN sessions s ON s.id = e.session_id
            \(whereSQL) ORDER BY e.id DESC LIMIT \(max(limit, 1))
        """
        return query(sql, values) { stmt in
            StoredEvent(
                id: Int(sqlite3_column_int64(stmt, 0)),
                timestamp: Self.text(stmt, 1) ?? "",
                sourceNodeId: Self.text(stmt, 2) ?? "",
                eventType: Self.text(stmt, 3),
                message: Self.text(stmt, 4),
                severity: Int(sqlite3_column_int(stmt, 5)),
                endpointUrl: Self.text(stmt, 6),
                sessionId: Self.int(stmt, 7),
                receivedAt: Self.text(stmt, 8))
        }
    }

    // Data Change Operations

    /// A whole notification batch in one transaction (strings rendered on the
    /// main actor, inserts on the database actor). `describe` renders values
    /// with the owning connection's type registry.
    @MainActor
    @discardableResult
    func saveDataChanges(_ changes: [OPCUADataChange], session: Int64? = nil,
                         describe: (VariantValue) -> String = { $0.description }) async -> Bool {
        let rows = changes.map {
            StoredDataChangeRow(timestamp: $0.timestamp, nodeId: $0.nodeId.toString(), displayName: $0.displayName,
                          value: describe($0.value.value.typedValue), dataType: $0.value.value.builtinType.displayName,
                          statusCode: $0.value.status.code,
                          sourceTimestamp: $0.value.sourceTimestamp, serverTimestamp: $0.value.serverTimestamp)
        }
        return await saveDataChangeRows(rows, session: session)
    }

    @discardableResult
    func saveDataChangeRows(_ rows: [StoredDataChangeRow], session: Int64?) async -> Bool {
        guard !rows.isEmpty else { return true }
        guard await prepareWrite() else { return false }
        guard recordingAllowed() else {
            health.droppedRows += rows.count
            return false
        }
        let sql = """
            INSERT INTO data_changes (timestamp, node_id, display_name, value, data_type, status_code, session_id,
                                      received_at, source_timestamp, server_timestamp)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        // One receive time per batch; the id keeps the order inside it.
        let received = SQLValue.text(HistoryTimestamp.string(from: clock()))
        func optionalTime(_ date: Date?) -> SQLValue { date.map { .text(HistoryTimestamp.string(from: $0)) } ?? .null }
        let ok = insertBatch(sql, rows) { row in
            [.text(HistoryTimestamp.string(from: row.timestamp)), .text(row.nodeId), .text(row.displayName),
             .text(row.value), .text(row.dataType), .int(Int64(row.statusCode)), sessionValue(session),
             received, optionalTime(row.sourceTimestamp), optionalTime(row.serverTimestamp)]
        }
        if ok {
            noteWriteSuccess()
            bumpCount(session, .dataChanges, by: rows.count)
        }
        return ok
    }

    /// Single data change from pre-rendered strings (tests, tools).
    @discardableResult
    func saveDataChangeSync(
        timestamp: Date,
        nodeId: String,
        displayName: String,
        valueDescription: String,
        dataType: String,
        statusCode: UInt32,
        session: Int64? = nil
    ) async -> Bool {
        await saveDataChangeRows([StoredDataChangeRow(timestamp: timestamp, nodeId: nodeId, displayName: displayName,
                                                      value: valueDescription, dataType: dataType,
                                                      statusCode: statusCode)],
                                 session: session)
    }

    /// Recent data changes across all nodes (for the History overview).
    func getRecentDataChanges(limit: Int = 500) async -> [StoredDataChange] {
        await getDataChanges(filter: LocalHistoryFilter(), before: nil, limit: limit)
    }

    /// Newest received first (a server clock running ahead can't pin rows to
    /// the top), all filters in SQL; `before` continues after the last row of
    /// the previous page. `ascending` lists by `timestamp` (charts).
    /// Cancelling the calling task stops the query (see `interruptible`).
    func getDataChanges(filter: LocalHistoryFilter, before: LocalHistoryCursor?, limit: Int,
                        ascending: Bool = false) async -> [StoredDataChange] {
        await interruptible(empty: []) {
            dataChangeRows(filter: filter, before: before, limit: limit, ascending: ascending)
        }
    }

    private func dataChangeRows(filter: LocalHistoryFilter, before: LocalHistoryCursor?, limit: Int,
                                ascending: Bool) -> [StoredDataChange] {
        guard ensureInitialized() else { return [] }
        let (whereSQL, values) = localWhere(alias: "d", nodeColumn: "node_id", filter: filter,
                                            before: ascending ? nil : before,
                                            searchColumns: ["d.node_id", "d.display_name", "d.value", "d.data_type"])
        let order = ascending ? "d.timestamp ASC, d.id ASC" : "d.id DESC"
        let sql = """
            SELECT d.id, d.timestamp, d.node_id, d.display_name, d.value, d.data_type, d.status_code, s.endpoint_url, d.session_id,
                   d.received_at, d.source_timestamp, d.server_timestamp
            FROM data_changes d LEFT JOIN sessions s ON s.id = d.session_id
            \(whereSQL) ORDER BY \(order) LIMIT \(max(limit, 1))
        """
        return query(sql, values) { stmt in
            StoredDataChange(
                id: Int(sqlite3_column_int64(stmt, 0)),
                timestamp: Self.text(stmt, 1) ?? "",
                nodeId: Self.text(stmt, 2) ?? "",
                displayName: Self.text(stmt, 3),
                value: Self.text(stmt, 4),
                dataType: Self.text(stmt, 5),
                statusCode: UInt32(truncatingIfNeeded: sqlite3_column_int64(stmt, 6)),
                endpointUrl: Self.text(stmt, 7),
                sessionId: Self.int(stmt, 8),
                receivedAt: Self.text(stmt, 9),
                sourceTimestamp: Self.text(stmt, 10),
                serverTimestamp: Self.text(stmt, 11))
        }
    }

    /// Newest values of one node (optionally of one server and time range).
    func getDataHistory(forNodeId nodeId: String, endpointUrl: String? = nil,
                        from: Date? = nil, to: Date? = nil, limit: Int = 1000) async -> [StoredDataChange] {
        await getDataChanges(filter: LocalHistoryFilter(endpointUrl: endpointUrl, nodeId: nodeId, from: from, to: to),
                       before: nil, limit: limit)
    }

    /// WHERE clause for the Local DB tables: node, server, time range, search
    /// (LIKE with escaped wildcards) and the keyset cursor.
    private func localWhere(alias: String, nodeColumn: String, filter: LocalHistoryFilter,
                            before: LocalHistoryCursor?, searchColumns: [String]) -> (String, [SQLValue]) {
        var clauses: [String] = []
        var values: [SQLValue] = []
        func placeholder(_ value: SQLValue) -> String {
            values.append(value)
            return "?\(values.count)"
        }
        if let nodeId = filter.nodeId {
            clauses.append("\(alias).\(nodeColumn) = \(placeholder(.text(nodeId)))")
        }
        if let endpoint = filter.endpointUrl {
            clauses.append("s.endpoint_url = \(placeholder(.text(endpoint)))")
        }
        if let from = filter.from {
            clauses.append("\(alias).timestamp >= \(placeholder(.text(HistoryTimestamp.string(from: from))))")
        }
        if let to = filter.to {
            clauses.append("\(alias).timestamp <= \(placeholder(.text(HistoryTimestamp.string(from: to))))")
        }
        let search = filter.search.trimmingCharacters(in: .whitespaces)
        if !search.isEmpty {
            let pattern = placeholder(.text(Self.likePattern(search)))
            let columns = searchColumns + ["s.endpoint_url"]
            clauses.append("(" + columns.map { "\($0) LIKE \(pattern) ESCAPE '\\'" }.joined(separator: " OR ") + ")")
        }
        if let before {
            clauses.append("\(alias).id < \(placeholder(.int(Int64(before.id))))")
        }
        return (clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND "), values)
    }

    /// "%text%" with %, _ and \ escaped (bound, never interpolated).
    private static func likePattern(_ text: String) -> String {
        var escaped = ""
        for character in text {
            if character == "%" || character == "_" || character == "\\" { escaped.append("\\") }
            escaped.append(character)
        }
        return "%" + escaped + "%"
    }

    // Method Call Log

    /// Persist one method-call invocation. Caller passes pre-rendered argument
    /// strings (extracted on MainActor) so the actor never touches OPCUAVariant.
    @discardableResult
    func saveMethodCall(
        timestamp: Date,
        methodNodeId: String,
        objectNodeId: String,
        methodName: String,
        inputArguments: String,
        outputArguments: String,
        statusCode: String,
        succeeded: Bool,
        session: Int64? = nil
    ) async -> Bool {
        guard !skipUnrecordedWhileExclusive(session), await prepareWrite() else { return false }
        let sql = """
            INSERT INTO method_calls
                (timestamp, method_node_id, object_node_id, method_name,
                 input_arguments, output_arguments, status_code, succeeded, session_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        let ok = executeWrite(sql, [
            .text(HistoryTimestamp.string(from: timestamp)), .text(methodNodeId), .text(objectNodeId),
            .text(methodName), .text(inputArguments), .text(outputArguments), .text(statusCode),
            .int(succeeded ? 1 : 0), sessionValue(session)])
        if ok {
            noteWriteSuccess()
            bumpCount(session, .methodCalls, by: 1)
        }
        return ok
    }

    func getRecentMethodCalls(limit: Int = 200) async -> [StoredMethodCall] {
        await getMethodCalls(filter: LocalHistoryFilter(), before: nil, limit: limit)
    }

    /// Cancelling the calling task stops the query (see `interruptible`).
    func getMethodCalls(filter: LocalHistoryFilter, before: LocalHistoryCursor?, limit: Int) async -> [StoredMethodCall] {
        await interruptible(empty: []) { methodCallRows(filter: filter, before: before, limit: limit) }
    }

    private func methodCallRows(filter: LocalHistoryFilter, before: LocalHistoryCursor?, limit: Int) -> [StoredMethodCall] {
        guard ensureInitialized() else { return [] }
        let (whereSQL, values) = localWhere(
            alias: "m", nodeColumn: "method_node_id", filter: filter, before: before,
            searchColumns: ["m.method_node_id", "m.object_node_id", "m.method_name", "m.input_arguments",
                            "m.output_arguments", "m.status_code"])
        let sql = """
            SELECT m.id, m.timestamp, m.method_node_id, m.object_node_id, m.method_name,
                   m.input_arguments, m.output_arguments, m.status_code, m.succeeded, s.endpoint_url, m.session_id
            FROM method_calls m LEFT JOIN sessions s ON s.id = m.session_id
            \(whereSQL) ORDER BY m.id DESC LIMIT \(max(limit, 1))
        """
        return query(sql, values) { stmt in
            StoredMethodCall(
                id: Int(sqlite3_column_int64(stmt, 0)),
                timestamp: Self.text(stmt, 1) ?? "",
                methodNodeId: Self.text(stmt, 2) ?? "",
                objectNodeId: Self.text(stmt, 3),
                methodName: Self.text(stmt, 4),
                inputArguments: Self.text(stmt, 5),
                outputArguments: Self.text(stmt, 6),
                statusCode: Self.text(stmt, 7),
                succeeded: sqlite3_column_int(stmt, 8) != 0,
                endpointUrl: Self.text(stmt, 9),
                sessionId: Self.int(stmt, 10))
        }
    }

    // Connection History

    /// Store only the SHA256 hash of the username for pseudonymized statistics.
    /// Plaintext credentials are never persisted in SQLite; use KeychainService instead.
    /// Returns the row id for `markConnectionEnded`.
    @discardableResult
    func saveConnectionStart(endpointUrl: String, securityMode: String, securityPolicy: String, username: String?,
                             session: Int64? = nil) async -> Int64? {
        guard !refuseRecordingWhileExclusive(), await prepareWrite() else { return nil }
        let sql = """
            INSERT INTO connection_history (endpoint_url, security_mode, security_policy, username_hash, connected_at, status, session_id)
            VALUES (?, ?, ?, ?, ?, 'connected', ?)
        """
        let userHash: SQLValue = username.flatMap { $0.isEmpty ? nil : SQLValue.text(Self.sha256Hex($0)) } ?? .null
        guard executeWrite(sql, [.text(endpointUrl), .text(securityMode), .text(securityPolicy), userHash,
                                 .text(HistoryTimestamp.string(from: clock())), sessionValue(session)])
        else { return nil }
        noteWriteSuccess()
        let id = sqlite3_last_insert_rowid(db)
        openConnectionRecords.insert(id)
        return id
    }

    /// Closes a connection record (disconnect, lost, …) once.
    @discardableResult
    func markConnectionEnded(_ id: Int64?, reason: SessionEndReason) async -> Bool {
        guard let id else { return false }
        openConnectionRecords.remove(id)
        guard await prepareWrite() else { return false }
        return executeWrite("UPDATE connection_history SET disconnected_at = ?1, status = ?2 WHERE id = ?3 AND disconnected_at IS NULL",
                            [.text(HistoryTimestamp.string(from: clock())), .text(reason.rawValue), .int(id)])
    }

    /// Internal so @testable import can reach it from XCTests. Not exposed to
    /// the public API surface.
    nonisolated static func sha256Hex(_ input: String) -> String {
        let bytes = [UInt8](input.utf8)
        var hash = [UInt8](repeating: 0, count: 32)
        // Minimal SHA256: use CommonCrypto via CC_SHA256.
        bytes.withUnsafeBufferPointer { buf in
            _ = CC_SHA256(buf.baseAddress, CC_LONG(buf.count), &hash)
        }
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    func getConnectionHistory(limit: Int = 50) -> [StoredConnection] {
        getConnectionHistory(search: "", endpointUrl: nil, limit: limit)
    }

    func getConnectionHistory(search: String, endpointUrl: String?, limit: Int) -> [StoredConnection] {
        guard ensureInitialized() else { return [] }
        var clauses: [String] = []
        var values: [SQLValue] = []
        if let endpointUrl {
            values.append(.text(endpointUrl))
            clauses.append("endpoint_url = ?\(values.count)")
        }
        let trimmed = search.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty {
            values.append(.text(Self.likePattern(trimmed)))
            let p = "?\(values.count)"
            clauses.append("(endpoint_url LIKE \(p) ESCAPE '\\' OR security_mode LIKE \(p) ESCAPE '\\' OR security_policy LIKE \(p) ESCAPE '\\' OR status LIKE \(p) ESCAPE '\\')")
        }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let sql = """
            SELECT id, endpoint_url, security_mode, security_policy, connected_at, status, disconnected_at, session_id
            FROM connection_history \(whereSQL) ORDER BY connected_at DESC, id DESC LIMIT \(max(limit, 1))
        """
        return query(sql, values) { stmt in
            StoredConnection(
                id: Int(sqlite3_column_int64(stmt, 0)),
                endpointUrl: Self.text(stmt, 1) ?? "",
                securityMode: Self.text(stmt, 2),
                securityPolicy: Self.text(stmt, 3),
                connectedAt: Self.text(stmt, 4),
                status: Self.text(stmt, 5),
                disconnectedAt: Self.text(stmt, 6),
                sessionId: Self.int(stmt, 7))
        }
    }

    /// Servers that have recorded sessions (server filter of the Local DB tab).
    func recordedEndpoints() -> [String] {
        guard ensureInitialized() else { return [] }
        return query("SELECT DISTINCT endpoint_url FROM sessions ORDER BY endpoint_url") { Self.text($0, 0) ?? "" }
    }

    // NodeSet Imports

    @discardableResult
    func saveNodeSetImport(filename: String, namespaceUri: String?, nodeCount: Int, content: String) async -> Bool {
        guard await prepareWrite() else { return false }
        let sql = """
            INSERT INTO nodeset_imports (filename, namespace_uri, node_count, content)
            VALUES (?, ?, ?, ?)
        """
        return executeWrite(sql, [.text(filename), namespaceUri.map { .text($0) } ?? .null,
                                  .int(Int64(nodeCount)), .text(content)])
    }

    func getNodeSetImports() -> [StoredNodeSet] {
        guard ensureInitialized() else { return [] }
        let sql = "SELECT id, filename, namespace_uri, node_count, imported_at FROM nodeset_imports ORDER BY imported_at DESC"
        return query(sql) { stmt in
            StoredNodeSet(
                id: Int(sqlite3_column_int64(stmt, 0)),
                filename: Self.text(stmt, 1) ?? "",
                namespaceUri: Self.text(stmt, 2),
                nodeCount: Int(sqlite3_column_int(stmt, 3)),
                importedAt: Self.text(stmt, 4))
        }
    }

    // Sessions

    /// Open a session row; the caller passes its id to later inserts. Nil when
    /// the INSERT failed (never the id of an unrelated row). `connection` is
    /// the still open connection record (`saveConnectionStart`) when recording
    /// is switched on again during a connection: it moves to the new session,
    /// so the later disconnect closes it.
    @discardableResult
    func startSession(endpointUrl: String, connection: Int64? = nil) async -> Int64? {
        guard !refuseRecordingWhileExclusive(), await prepareWrite() else { return nil }
        let started = HistoryTimestamp.string(from: clock())
        guard executeWrite("INSERT INTO sessions (endpoint_url, started_at) VALUES (?, ?)",
                           [.text(endpointUrl), .text(started)]) else { return nil }
        let id = sqlite3_last_insert_rowid(db)
        guard id > 0 else { return nil }
        noteWriteSuccess()
        activeSessionIds.insert(id)
        liveCounts[id] = SessionCounts()
        if let connection {
            executeWrite("UPDATE connection_history SET session_id = ?1 WHERE id = ?2 AND disconnected_at IS NULL",
                         [.int(id), .int(connection)])
        }
        return id
    }

    /// Closes a session: end time, cached counts, and the connection record
    /// of the session (status from `reason`). The default is a disconnect,
    /// the usual end of a session. `.recordingStopped` leaves the connection
    /// record open: the connection itself continues.
    @discardableResult
    func endSession(_ id: Int64?, reason: SessionEndReason = .disconnected) async -> Bool {
        guard let id, activeSessionIds.contains(id) else { return false }
        await awaitMaintenanceGate()
        guard activeSessionIds.remove(id) != nil else { return false }
        let counts = liveCounts.removeValue(forKey: id)
        guard ensureInitialized(), role != .archive else { return false }
        let ended = HistoryTimestamp.string(from: clock())
        let countValues: [SQLValue] = SessionTable.countedTables.map { table in
            counts.map { .int(Int64($0[table])) } ?? .null
        }
        let setCounts = SessionTable.countedTables.enumerated()
            .map { "\($0.element.countColumn) = ?\($0.offset + 3)" }.joined(separator: ", ")
        let closedRecords = reason.endsConnection
            ? query("SELECT id FROM connection_history WHERE session_id = ?1 AND disconnected_at IS NULL", [.int(id)]) {
                sqlite3_column_int64($0, 0)
            }
            : []
        let ok = inTransaction {
            guard executeWrite("UPDATE sessions SET ended_at = ?1, \(setCounts) WHERE id = ?2",
                               [.text(ended), .int(id)] + countValues) else { return false }
            guard reason.endsConnection else { return true }
            return executeWrite("""
                UPDATE connection_history SET disconnected_at = ?1, status = ?2
                WHERE session_id = ?3 AND disconnected_at IS NULL
            """, [.text(ended), .text(reason.rawValue), .int(id)])
        }
        if ok { openConnectionRecords.subtract(closedRecords) }
        return ok
    }

    @discardableResult
    func renameSession(_ id: Int64, name: String, notes: String? = nil) async -> Bool {
        guard await prepareWrite() else { return false }
        return executeWrite("UPDATE sessions SET name = ?, notes = ? WHERE id = ?",
                            [.text(name), notes.map { .text($0) } ?? .null, .int(id)])
    }

    /// Deletes a session and everything recorded in it, in short batches so
    /// recording of other connections continues. False for an open session
    /// or on a database error (the session row stays for a retry).
    @discardableResult
    func deleteSession(_ id: Int64) async -> Bool {
        guard !activeSessionIds.contains(id), await prepareWrite() else { return false }
        destructiveOpsInFlight += 1
        defer { destructiveOpsInFlight -= 1 }
        return await deleteSessionData(id) != nil
    }

    /// Deletes several closed sessions; returns how many were deleted.
    @discardableResult
    func deleteSessions(_ ids: [Int64]) async -> Int {
        var deleted = 0
        for id in ids where await deleteSession(id) { deleted += 1 }
        return deleted
    }

    /// Batched delete of a session's rows and the session; nil on failure
    /// or when a restore replaced the file in between.
    private func deleteSessionData(_ id: Int64) async -> Int? {
        let generation = fileGeneration
        var total = 0
        for table in SessionTable.allCases {
            guard let deleted = await deleteInBatches(
                "DELETE FROM \(table.rawValue) WHERE rowid IN (SELECT rowid FROM \(table.rawValue) WHERE session_id = ?1 LIMIT \(Self.batchSize))",
                [.int(id)]), fileGeneration == generation else { return nil }
            total += deleted
        }
        guard executeWrite("DELETE FROM sessions WHERE id = ?", [.int(id)]) else { return nil }
        return total
    }

    /// Repeats a bounded DELETE in its own short transaction until it removes
    /// fewer rows than a batch; yields between batches. Nil on failure or
    /// when a restore replaced the file during a yield.
    private func deleteInBatches(_ sql: String, _ values: [SQLValue]) async -> Int? {
        let generation = fileGeneration
        var total = 0
        while true {
            guard fileGeneration == generation else { return nil }
            var changed = 0
            let ok = inTransaction {
                guard executeWrite(sql, values) else { return false }
                changed = Int(sqlite3_changes(db))
                return true
            }
            guard ok else { return nil }
            total += changed
            guard changed >= Self.batchSize else { break }
            await afterBatch()
        }
        return total
    }

    /// Lets queued inserts run between batches and keeps the WAL small.
    private func afterBatch() async {
        batchesSinceCheckpoint += 1
        if batchesSinceCheckpoint >= 10 {
            batchesSinceCheckpoint = 0
            execute("PRAGMA wal_checkpoint(PASSIVE)")
        }
        await Task.yield()
    }

    /// Tables carrying a session_id (fixed allowlist for interpolated SQL).
    nonisolated private enum SessionTable: String, CaseIterable {
        case events, dataChanges = "data_changes", methodCalls = "method_calls"
        case writes = "write_operations", log = "session_log", connections = "connection_history"

        static let countedTables: [SessionTable] = [.dataChanges, .events, .methodCalls, .writes, .log]
        /// Tables with millions of rows (converted/trimmed in batches).
        static let recordingTables: [SessionTable] = [.events, .dataChanges, .methodCalls, .writes, .log]

        var countColumn: String {
            switch self {
            case .dataChanges: return "data_count"
            case .events: return "event_count"
            case .methodCalls: return "method_count"
            case .writes: return "write_count"
            case .log: return "log_count"
            case .connections: return ""
            }
        }

        /// Local insert time: created_at where the timestamp is the server's.
        var localTimeColumn: String {
            switch self {
            case .events, .dataChanges, .methodCalls: return "created_at"
            case .writes, .log: return "timestamp"
            case .connections: return "COALESCE(disconnected_at, connected_at)"
            }
        }

        var hasSQLiteLocalTime: Bool { localTimeColumn == "created_at" }

        /// What a session timeline sorts by: the local receive time where
        /// `timestamp` comes from the server (rows before v4 have none). The
        /// expression matches the index of these tables exactly.
        var timelineTimeColumn: String {
            switch self {
            case .dataChanges, .events: return "COALESCE(received_at, timestamp)"
            case .methodCalls, .writes, .log, .connections: return "timestamp"
            }
        }
    }

    @discardableResult
    func saveWrite(nodeId: String, displayName: String, value: String, dataType: String,
                   succeeded: Bool, status: String, session: Int64? = nil) async -> Bool {
        guard !skipUnrecordedWhileExclusive(session), await prepareWrite() else { return false }
        let sql = """
            INSERT INTO write_operations
                (session_id, timestamp, node_id, display_name, value, data_type, succeeded, status)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        """
        let ok = executeWrite(sql, [sessionValue(session), .text(HistoryTimestamp.string(from: clock())),
                                    .text(nodeId), .text(displayName), .text(value), .text(dataType),
                                    .int(succeeded ? 1 : 0), .text(status)])
        if ok {
            noteWriteSuccess()
            bumpCount(session, .writes, by: 1)
        }
        return ok
    }

    /// Free-form session entry (connection, subscription, error, note).
    @discardableResult
    func saveLogEntry(category: SessionEntry.Kind, message: String, details: String = "", session: Int64? = nil) async -> Bool {
        guard await prepareWrite() else { return false }
        let ok = executeWrite("INSERT INTO session_log (session_id, timestamp, category, message, details) VALUES (?, ?, ?, ?, ?)",
                              [sessionValue(session), .text(HistoryTimestamp.string(from: clock())),
                               .text(category.rawValue), .text(message), .text(details)])
        if ok {
            noteWriteSuccess()
            bumpCount(session, .log, by: 1)
        }
        return ok
    }

    func countSessions() -> Int {
        guard ensureInitialized() else { return 0 }
        return Int(queryInt("SELECT COUNT(*) FROM sessions") ?? 0)
    }

    /// Newest sessions first. Counts come from the live counters (open
    /// sessions) or the cached columns; a closed session without cache is
    /// counted once and cached.
    func getSessions(limit: Int = 200, offset: Int = 0) -> [StoredSession] {
        guard ensureInitialized() else { return [] }
        return sessions(where: "", [], limit: limit, offset: offset)
    }

    func getSession(_ id: Int64) -> StoredSession? {
        guard ensureInitialized() else { return nil }
        return sessions(where: "WHERE id = ?1", [.int(id)], limit: 1, offset: 0).first
    }

    private func sessions(where clause: String, _ values: [SQLValue], limit: Int, offset: Int) -> [StoredSession] {
        let countColumns = SessionTable.countedTables.map(\.countColumn).joined(separator: ", ")
        let sql = """
            SELECT id, endpoint_url, started_at, ended_at, name, notes, IFNULL(interrupted, 0), \(countColumns)
            FROM sessions \(clause) ORDER BY started_at DESC, id DESC LIMIT \(max(limit, 1)) OFFSET \(max(offset, 0))
        """
        let rows = query(sql, values) { stmt in
            SessionRowData(id: sqlite3_column_int64(stmt, 0), endpoint: Self.text(stmt, 1) ?? "",
                started: Self.text(stmt, 2) ?? "", ended: Self.text(stmt, 3),
                name: Self.text(stmt, 4), notes: Self.text(stmt, 5),
                interrupted: sqlite3_column_int(stmt, 6) != 0,
                cached: (0..<SessionTable.countedTables.count).map { Self.int(stmt, Int32(7 + $0)) })
        }
        return rows.map { row in
            let counts: SessionCounts
            if let live = liveCounts[row.id] {
                counts = live
            } else if row.cached.allSatisfy({ $0 != nil }) {
                var cached = SessionCounts()
                for (table, value) in zip(SessionTable.countedTables, row.cached) { cached[table] = Int(value ?? 0) }
                counts = cached
            } else {
                counts = countRows(of: row.id)
                cacheCounts(counts, for: row.id)
            }
            return StoredSession(
                id: row.id, endpointUrl: row.endpoint,
                startedAt: HistoryTimestamp.date(from: row.started) ?? Date.distantPast,
                endedAt: row.ended.flatMap(HistoryTimestamp.date(from:)),
                name: row.name, notes: row.notes,
                dataChangeCount: counts[.dataChanges], eventCount: counts[.events],
                methodCallCount: counts[.methodCalls], writeCount: counts[.writes], logCount: counts[.log],
                isActive: activeSessionIds.contains(row.id),
                wasInterrupted: row.interrupted)
        }
    }

    /// Best effort from a read path: skipped while a rebuild or restore owns
    /// the file (the write would wait for the busy timeout); a failure is not
    /// a recording problem, so it never alerts.
    private func cacheCounts(_ counts: SessionCounts, for id: Int64) {
        guard !activeSessionIds.contains(id), !exclusiveMaintenance else { return }
        let assignments = SessionTable.countedTables.enumerated()
            .map { "\($0.element.countColumn) = ?\($0.offset + 2)" }.joined(separator: ", ")
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "UPDATE sessions SET \(assignments) WHERE id = ?1", -1, &stmt, nil) == SQLITE_OK
        else { return }
        bind(stmt, [.int(id)] + SessionTable.countedTables.map { .int(Int64(counts[$0])) })
        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE {
            dbLogger.debug("count cache not written (\(rc))")
        }
    }

    // Timeline

    /// One table's contribution to the session timeline.
    nonisolated private struct TimelinePart {
        let rank: Int
        let table: SessionTable
        /// kind, node, title, value, status, extra (SQL expressions).
        let columns: String
        let searchColumns: [String]
        var filter = ""
        var statusColumn: String?

        /// Sort/paging time (local) and the time the server delivered, if different.
        var time: String { table.timelineTimeColumn }
        var sourceTime: String { time == "timestamp" ? "NULL" : "timestamp" }
    }

    private func timelineParts(kinds: Set<SessionEntry.Kind>) -> [TimelinePart] {
        var parts: [TimelinePart] = []
        if kinds.contains(.dataChange) {
            parts.append(TimelinePart(rank: 0, table: .dataChanges,
                                      columns: "'data', node_id, display_name, value, CAST(status_code AS TEXT), data_type",
                                      searchColumns: ["node_id", "display_name", "value", "data_type"],
                                      statusColumn: "status_code"))
        }
        if kinds.contains(.event) {
            parts.append(TimelinePart(rank: 1, table: .events,
                                      columns: "'event', source_node_id, event_type, message, CAST(severity AS TEXT), fields",
                                      searchColumns: ["source_node_id", "event_type", "message", "fields"]))
        }
        if kinds.contains(.methodCall) {
            parts.append(TimelinePart(rank: 2, table: .methodCalls,
                                      columns: "'method', method_node_id, method_name, input_arguments, status_code, output_arguments",
                                      searchColumns: ["method_node_id", "object_node_id", "method_name", "input_arguments",
                                                      "output_arguments", "status_code"]))
        }
        if kinds.contains(.write) {
            parts.append(TimelinePart(rank: 3, table: .writes,
                                      columns: "'write', node_id, display_name, value, status, data_type",
                                      searchColumns: ["node_id", "display_name", "value", "status"]))
        }
        let logKinds = kinds.filter(\.isLogCategory)
        if !logKinds.isEmpty {
            let list = logKinds.map { "'\($0.rawValue)'" }.sorted().joined(separator: ",")
            parts.append(TimelinePart(rank: 4, table: .log,
                                      columns: "category, '', message, details, '', ''",
                                      searchColumns: ["message", "details", "category"],
                                      filter: "category IN (\(list))"))
        }
        return parts
    }

    /// Session timeline, newest first (or oldest first with `ascending`).
    /// `search` is matched in SQL over every entry of the session; `cursor`
    /// continues after the last row of the previous page; `until` starts the
    /// timeline at a point in time. `limit` nil = all. Cancelling the
    /// calling task stops the query (see `interruptible`).
    func getSessionEntries(_ sessionId: Int64, kinds: Set<SessionEntry.Kind> = Set(SessionEntry.Kind.allCases),
                           limit: Int? = 2000, search: String = "", after cursor: SessionTimelineCursor? = nil,
                           until: Date? = nil, ascending: Bool = false) async -> [SessionEntry] {
        await interruptible(empty: []) {
            sessionEntryRows(sessionId, kinds: kinds, limit: limit, search: search, after: cursor,
                             until: until, ascending: ascending)
        }
    }

    private func sessionEntryRows(_ sessionId: Int64, kinds: Set<SessionEntry.Kind>, limit: Int?, search: String,
                                  after cursor: SessionTimelineCursor?, until: Date?, ascending: Bool) -> [SessionEntry] {
        guard ensureInitialized() else { return [] }
        let parts = timelineParts(kinds: kinds)
        guard !parts.isEmpty else { return [] }

        // ?1 session, ?2 LIKE pattern, ?3 status code, ?4/?5 cursor, ?6 until.
        let query = search.trimmingCharacters(in: .whitespaces)
        let statusCode = Self.statusCodeQuery(query)
        let order = ascending ? "ASC" : "DESC"
        let partLimit = limit.map { " LIMIT \(max($0, 1))" } ?? ""
        let selects = parts.map { part -> String in
            var conditions = ["session_id = ?1"]
            if !part.filter.isEmpty { conditions.append(part.filter) }
            if !query.isEmpty {
                var matches = part.searchColumns.map { "\($0) LIKE ?2 ESCAPE '\\'" }
                if let column = part.statusColumn, statusCode != nil { matches.append("\(column) = ?3") }
                conditions.append("(" + matches.joined(separator: " OR ") + ")")
            }
            if let cursor {
                conditions.append(Self.cursorCondition(rank: part.rank, time: part.time, cursor: cursor, ascending: ascending))
            }
            if until != nil { conditions.append(ascending ? "\(part.time) >= ?6" : "\(part.time) <= ?6") }
            return """
                SELECT * FROM (SELECT \(part.rank) AS rank, id, \(part.time) AS time, \(part.columns), \(part.sourceTime)
                FROM \(part.table.rawValue)
                WHERE \(conditions.joined(separator: " AND ")) ORDER BY \(part.time) \(order), id \(order)\(partLimit))
                """
        }
        var sql = selects.joined(separator: " UNION ALL ") + " ORDER BY 3 \(order), 1 \(order), 2 \(order)"
        if let limit { sql += " LIMIT \(max(limit, 1))" }

        let values: [SQLValue] = [
            .int(sessionId),
            .text(Self.likePattern(query)),
            .int(Int64(statusCode ?? 0)),
            .text(cursor?.timestamp ?? ""),
            .int(cursor?.id ?? 0),
            .text(until.map(HistoryTimestamp.string(from:)) ?? "")
        ]
        return self.query(sql, values) { stmt in
            let rawKind = Self.text(stmt, 3) ?? ""
            let kind: SessionEntry.Kind = switch rawKind {
            case "data": .dataChange
            case "event": .event
            case "method": .methodCall
            case "write": .write
            default: SessionEntry.Kind(rawValue: rawKind) ?? .note
            }
            let raw = Self.text(stmt, 2) ?? ""
            return SessionEntry(
                kind: kind, rowId: sqlite3_column_int64(stmt, 1),
                timestamp: HistoryTimestamp.date(from: raw) ?? Date.distantPast,
                nodeId: Self.text(stmt, 4) ?? "", title: Self.text(stmt, 5) ?? "",
                value: Self.text(stmt, 6) ?? "", status: Self.text(stmt, 7) ?? "",
                extra: Self.text(stmt, 8) ?? "", rawTimestamp: raw,
                sourceTimestamp: Self.text(stmt, 9).flatMap(HistoryTimestamp.date(from:)))
        }
    }

    /// Rows after `cursor` in (time, rank, id) order; rank is constant per
    /// part, so the comparison reduces to time/id per table.
    private static func cursorCondition(rank: Int, time: String, cursor: SessionTimelineCursor, ascending: Bool) -> String {
        let later = ascending ? ">" : "<"
        if rank == cursor.rank { return "(\(time), id) \(later) (?4, ?5)" }
        let rankIsLater = ascending ? rank > cursor.rank : rank < cursor.rank
        return rankIsLater ? "\(time) \(later)= ?4" : "\(time) \(later) ?4"
    }

    /// "0x80340000" or "Good" also match the numeric status of data changes.
    private static func statusCodeQuery(_ text: String) -> UInt32? {
        let lower = text.lowercased()
        if lower == "good" { return 0 }
        guard lower.hasPrefix("0x") else { return nil }
        return UInt32(lower.dropFirst(2), radix: 16)
    }

    // Export

    /// Streams a session to `url` page by page (CSV or JSON), so neither the
    /// app nor the database actor holds the whole session; inserts of other
    /// connections run between the pages. A cancelled or failed export
    /// removes the partial file. Returns the number of entries written.
    func exportSession(_ sessionId: Int64, format: SessionExportFormat, excelCompatible: Bool = false,
                       to url: URL, progress: @escaping @Sendable (_ written: Int, _ total: Int) -> Void = { _, _ in }) async throws -> Int {
        guard ensureInitialized() else { throw openError ?? DatabaseError.notOpen(dbPath) }
        let generation = fileGeneration
        let session = getSession(sessionId)
        let total = session?.totalCount ?? 0
        let writer = SessionExportWriter(format: format, excelCompatible: excelCompatible)

        let fileManager = FileManager.default
        guard fileManager.createFile(atPath: url.path(percentEncoded: false), contents: nil) else {
            throw DatabaseError.file(String(localized: "The export file could not be created."))
        }
        var written = 0
        do {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.write(contentsOf: writer.header(session: session))
            var cursor: SessionTimelineCursor?
            while true {
                try Task.checkCancellation()
                // A restore during a pause would continue with another history.
                guard fileGeneration == generation else { throw DatabaseError.busy }
                let page = sessionEntryRows(sessionId, kinds: Set(SessionEntry.Kind.allCases), limit: 5000,
                                            search: "", after: cursor, until: nil, ascending: true)
                guard !page.isEmpty else { break }
                var chunk = Data()
                for entry in page {
                    chunk.append(writer.row(entry, isFirst: written == 0))
                    written += 1
                }
                try handle.write(contentsOf: chunk)
                cursor = page.last?.cursor
                progress(written, max(total, written))
                await Task.yield()
            }
            try handle.write(contentsOf: writer.footer())
        } catch {
            try? fileManager.removeItem(at: url)
            throw error
        }
        return written
    }

    // Backup, archive, restore

    /// Consistent copy of the whole database via SQLite's online backup, in
    /// steps so recording continues; `progress` gets 0…1.
    func backupDatabase(to url: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws(DatabaseError) {
        guard ensureInitialized() else { throw openError ?? .notOpen(dbPath) }
        try? FileManager.default.removeItem(at: url)
        var destination: OpaquePointer?
        guard sqlite3_open_v2(url.path(percentEncoded: false), &destination,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            let error = DatabaseError(code: sqlite3_errcode(destination), message: String(cString: sqlite3_errmsg(destination)))
            sqlite3_close(destination)
            throw error
        }
        defer { sqlite3_close(destination) }
        // A plain single file; no journal next to it.
        sqlite3_exec(destination, "PRAGMA journal_mode=OFF", nil, nil, nil)
        guard let backup = sqlite3_backup_init(destination, "main", db, "main") else {
            throw DatabaseError(code: sqlite3_errcode(destination), message: String(cString: sqlite3_errmsg(destination)))
        }
        var rc: Int32
        repeat {
            rc = sqlite3_backup_step(backup, 1024)
            let total = sqlite3_backup_pagecount(backup)
            if total > 0 { progress?(1 - Double(sqlite3_backup_remaining(backup)) / Double(total)) }
            if rc == SQLITE_OK || rc == SQLITE_BUSY || rc == SQLITE_LOCKED { await Task.yield() }
        } while rc == SQLITE_OK || rc == SQLITE_BUSY || rc == SQLITE_LOCKED
        sqlite3_backup_finish(backup)
        guard rc == SQLITE_DONE else {
            let error = DatabaseError(code: sqlite3_errcode(destination), message: String(cString: sqlite3_errmsg(destination)))
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        progress?(1)
    }

    /// Opens a backup for viewing: the file is copied into the app's temporary
    /// folder (sandbox: only the chosen file is readable, and SQLite needs to
    /// write next to it) and migrated there. Call `discardArchive()` when done.
    static func openArchive(at url: URL) async throws(DatabaseError) -> DatabaseManager {
        try await openArchiveCopy(at: url).archive
    }

    /// `openArchive`, plus whether the backup holds a 1.x history (read
    /// from the copy before it is migrated).
    private static func openArchiveCopy(at url: URL) async throws(DatabaseError) -> (archive: DatabaseManager, wasLegacy: Bool) {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "iopc-archive-\(UUID().uuidString)", directoryHint: .isDirectory)
        let copy = folder.appending(path: "archive.sqlite")
        let copied: Result<Void, DatabaseError> = await Task.detached(priority: .userInitiated) {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: url, to: copy)
                return .success(())
            } catch {
                return .failure(.file(error.localizedDescription))
            }
        }.value
        if case .failure(let error) = copied { throw error }
        let wasLegacy = isLegacyHistory(at: copy)
        let archive = DatabaseManager(databaseURL: copy, role: .archive)
        if let error = await archive.validate() {
            await archive.discardArchive()
            throw error
        }
        return (archive, wasLegacy)
    }

    /// A history written by 1.x: schema before v3 with recording tables
    /// (the same rule as the upgrade of the app database at launch).
    private nonisolated static func isLegacyHistory(at url: URL) -> Bool {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(url.path(percentEncoded: false), &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            return false
        }
        func scalar(_ sql: String) -> Int64? {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW else {
                return nil
            }
            return sqlite3_column_int64(stmt, 0)
        }
        guard let version = scalar("PRAGMA user_version"), version < 3 else { return false }
        let tables = scalar("""
            SELECT COUNT(*) FROM sqlite_master WHERE type = 'table'
                AND name IN ('sessions', 'data_changes', 'events', 'connection_history')
            """)
        return (tables ?? 0) > 0
    }

    /// Nil when the database opened (and is a history database).
    func validate() -> DatabaseError? {
        ensureInitialized() ? nil : (openError ?? .notOpen(dbPath))
    }

    /// Closes an opened backup and deletes its private copy.
    func discardArchive() {
        guard role == .archive else { return }
        close()
        try? FileManager.default.removeItem(at: databaseURL.deletingLastPathComponent())
    }

    /// Replaces the history with a backup. The current database is saved to
    /// `Backups/` first (`safetyCopy`). Refused while anything records, a
    /// recorded connection is open, or a cleanup or delete is running. A
    /// 1.x backup keeps everything: the automatic cleanup goes off.
    func restore(from url: URL) async throws(DatabaseError) -> RestoreResult {
        guard role != .archive else { throw .archiveIsReadOnly }
        try checkWholeFileAccess()
        guard ensureInitialized() else { throw openError ?? .notOpen(dbPath) }

        let (source, wasLegacy) = try await Self.openArchiveCopy(at: url)
        let sourcePath = source.databaseURL
        await source.close()
        defer { Task { await source.discardArchive() } }

        let backups = databaseURL.deletingLastPathComponent().appending(path: "Backups", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        let stamp = HistoryTimestamp.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let safety = backups.appending(path: "before-restore-\(stamp).sqlite")
        try await backupDatabase(to: safety)

        // The copies above suspended: check again right before taking the file.
        try checkWholeFileAccess()
        guard beginExclusiveMaintenance() else { throw .busy }
        defer { endExclusiveMaintenance() }
        rollbackDanglingTransaction()

        var sourceHandle: OpaquePointer?
        guard sqlite3_open_v2(sourcePath.path(percentEncoded: false), &sourceHandle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            let error = DatabaseError(code: sqlite3_errcode(sourceHandle), message: String(cString: sqlite3_errmsg(sourceHandle)))
            sqlite3_close(sourceHandle)
            throw error
        }
        defer { sqlite3_close(sourceHandle) }
        guard let backup = sqlite3_backup_init(db, "main", sourceHandle, "main") else {
            throw DatabaseError(code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
        }
        // One step: readers must never see a half-restored database.
        fileGeneration &+= 1
        let rc = sqlite3_backup_step(backup, -1)
        sqlite3_backup_finish(backup)
        guard rc == SQLITE_DONE else {
            throw DatabaseError(code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
        }
        // The restored file is already at the current schema, so the check
        // at open can't see that it came from 1.x. Decided before reopening,
        // which schedules the next cleanup. Unlike the upgrade at launch an
        // earlier choice doesn't count: the user asked for this history back.
        var turnedOff = false
        if wasLegacy, role == .app {
            turnedOff = HistoryRetentionPolicy.keepEverythingAfterRestore(in: settings)
        }
        liveCounts = [:]
        close()
        didCloseInterruptedRecords = false
        guard ensureInitialized() else { throw openError ?? .notOpen(dbPath) }
        execute("PRAGMA wal_checkpoint(TRUNCATE)")
        return RestoreResult(safetyCopy: safety, automaticCleanupTurnedOff: turnedOff)
    }

    // Maintenance

    /// Bytes in use (pages minus free pages); the file itself only shrinks
    /// with incremental vacuum or a rebuild.
    private func usedBytes() -> Int64 {
        let pageSize = queryInt("PRAGMA page_size") ?? 4096
        let pages = queryInt("PRAGMA page_count") ?? 0
        let free = queryInt("PRAGMA freelist_count") ?? 0
        return max(pages - free, 0) * pageSize
    }

    /// Pages of the given tables and their indexes (dbstat); nil when this
    /// SQLite build has no dbstat table.
    private func pageBytes(ofTables tables: [String]) -> Int64? {
        let list = tables.map { "'\($0)'" }.joined(separator: ",")
        let names = query("SELECT name FROM sqlite_master WHERE tbl_name IN (\(list)) AND type IN ('table', 'index')") {
            Self.text($0, 0) ?? ""
        }
        var total: Int64 = 0
        for name in names where !name.isEmpty {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "SELECT IFNULL(SUM(pgsize), 0) FROM dbstat WHERE name = ?1", -1, &stmt, nil) == SQLITE_OK
            else { return nil }
            bind(stmt, [.text(name)])
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            total += sqlite3_column_int64(stmt, 0)
        }
        return total
    }

    /// What the size limit can't free: imported NodeSets (full XML),
    /// connection records and migration state. Without dbstat the NodeSet
    /// text is the estimate (it is by far the largest part).
    private func nonRecordingBytes() -> Int64 {
        if let bytes = pageBytes(ofTables: ["nodeset_imports", "connection_history", "meta"]) { return bytes }
        return queryInt("SELECT IFNULL(SUM(length(content)) + SUM(length(filename)), 0) FROM nodeset_imports") ?? 0
    }

    private func fileBytes() -> (main: Int64, wal: Int64, shm: Int64) {
        func size(_ path: String) -> Int64 {
            ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
        }
        return (size(dbPath), size(dbPath + "-wal"), size(dbPath + "-shm"))
    }

    /// What Optimize would do now (for the confirmation dialog).
    func optimizationPlan() -> OptimizationPlan {
        guard ensureInitialized() else {
            return OptimizationPlan(mode: .incremental, fileBytes: 0, usedBytes: 0, reclaimableBytes: 0,
                                    requiredFreeBytes: 0, availableBytes: nil, activeRecordings: activeSessionIds.count,
                                    openConnections: openConnectionRecords.count)
        }
        let files = fileBytes()
        let used = usedBytes()
        let pageSize = queryInt("PRAGMA page_size") ?? 4096
        let free = (queryInt("PRAGMA freelist_count") ?? 0) * pageSize
        let incremental = queryInt("PRAGMA auto_vacuum") == 2
        return OptimizationPlan(
            mode: incremental ? .incremental : .rebuild,
            fileBytes: files.main + files.wal + files.shm,
            usedBytes: used,
            reclaimableBytes: free + files.wal,
            // A rebuild writes a temporary copy plus the WAL: about twice the data.
            requiredFreeBytes: incremental ? 0 : used * 2 + 64 * 1_048_576,
            availableBytes: availableDiskBytes(),
            activeRecordings: activeSessionIds.count,
            openConnections: openConnectionRecords.count)
    }

    /// Compacts the database. Incremental mode frees pages in small steps
    /// (recording continues, `progress` 0…1); a database created before 2.0
    /// needs one full rebuild, which runs on its own connection while writes
    /// wait, and only when nothing records (`progress` nil = indeterminate).
    @discardableResult
    func optimize(progress: @escaping @Sendable (Double?) -> Void = { _ in }) async throws(DatabaseError) -> OptimizationResult {
        guard role != .archive else { throw .archiveIsReadOnly }
        let plan = optimizationPlan()
        guard isInitialized else { throw openError ?? .notOpen(dbPath) }
        if let reason = plan.blockingReason { throw reason }

        switch plan.mode {
        case .incremental:
            await reclaimFreePages(progress: progress)
        case .rebuild:
            // No DELETE of a cleanup may run beside the VACUUM on its own
            // connection (it would fail as busy and report a recording error).
            try checkWholeFileAccess()
            guard beginExclusiveMaintenance() else { throw .busy }
            progress(nil)
            rollbackDanglingTransaction()
            let path = dbPath
            let result = await Task.detached(priority: .utility) { Self.rebuild(path: path) }.value
            endExclusiveMaintenance()
            if case .failure(let error) = result { throw error }
        }
        execute("PRAGMA wal_checkpoint(TRUNCATE)")
        progress(1)
        let after = fileBytes()
        return OptimizationResult(bytesBefore: plan.fileBytes, bytesAfter: after.main + after.wal + after.shm)
    }

    /// Optimize without progress (About window); false on failure.
    @discardableResult
    func vacuum() async -> Bool {
        do {
            try await optimize()
            return true
        } catch {
            dbLogger.error("Optimize failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Full VACUUM on a separate connection; also switches the file to
    /// incremental auto-vacuum, so later optimizations never block.
    private nonisolated static func rebuild(path: String) -> Result<Void, DatabaseError> {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            let error = DatabaseError(code: sqlite3_errcode(handle), message: String(cString: sqlite3_errmsg(handle)))
            sqlite3_close(handle)
            return .failure(error)
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 30_000)
        sqlite3_exec(handle, "PRAGMA auto_vacuum=INCREMENTAL", nil, nil, nil)
        guard sqlite3_exec(handle, "VACUUM", nil, nil, nil) == SQLITE_OK else {
            return .failure(DatabaseError(code: sqlite3_errcode(handle), message: String(cString: sqlite3_errmsg(handle))))
        }
        sqlite3_exec(handle, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
        return .success(())
    }

    /// Returns free pages to the file system in small steps (incremental mode only).
    private func reclaimFreePages(progress: (@Sendable (Double?) -> Void)? = nil) async {
        guard queryInt("PRAGMA auto_vacuum") == 2 else { return }
        let initial = queryInt("PRAGMA freelist_count") ?? 0
        guard initial > 0 else { return }
        while let free = queryInt("PRAGMA freelist_count"), free > 0 {
            guard execute("PRAGMA incremental_vacuum(2000)") else { break }
            progress?(1 - Double(free) / Double(initial))
            await afterBatch()
        }
    }

    /// Applies the retention policy: age, then size, then gives the space back.
    @discardableResult
    func enforceRetention(_ policy: HistoryRetentionPolicy) async -> PurgeResult {
        var result = PurgeResult()
        guard role != .archive, ensureInitialized() else { return result }
        result.bytesBefore = usedBytes()
        result.bytesAfter = result.bytesBefore
        if policy.maxAgeDays > 0 {
            let cutoff = clock().addingTimeInterval(-Double(policy.maxAgeDays) * 86_400)
            result = result + (await purgeHistory(olderThan: cutoff))
        }
        if policy.maxSizeBytes > 0 {
            result = result + (await trimHistory(toMaxBytes: policy.maxSizeBytes))
        }
        result.bytesAfter = usedBytes()
        return result
    }

    /// "Clear old": whole sessions that ended before the cutoff (with writes,
    /// log, notes and connection records), entries without session older than
    /// the cutoff, and the part of a still-running session that is older.
    /// The cutoff uses local times, never the server's timestamps.
    @discardableResult
    func deleteOldRecords(olderThanDays days: Int) async -> PurgeResult {
        await purgeHistory(olderThan: clock().addingTimeInterval(-Double(max(days, 0)) * 86_400))
    }

    @discardableResult
    func purgeHistory(olderThan cutoff: Date) async -> PurgeResult {
        var result = PurgeResult()
        guard role != .archive, await prepareWrite() else {
            result.completed = false
            return result
        }
        // Checked after the gate: two cleanups waiting there must not both run.
        guard !isPurging else {
            result.completed = false
            result.skippedBusy = true
            return result
        }
        isPurging = true
        defer { isPurging = false }
        let generation = fileGeneration
        result.bytesBefore = usedBytes()
        let cutoffISO = HistoryTimestamp.string(from: cutoff)
        let cutoffSQLite = HistoryTimestamp.sqliteString(from: cutoff)

        // 1. Closed sessions that ended before the cutoff, completely.
        let expired = query("SELECT id FROM sessions WHERE COALESCE(ended_at, started_at) < ?1 ORDER BY started_at",
                            [.text(cutoffISO)]) { sqlite3_column_int64($0, 0) }
        for id in expired where !activeSessionIds.contains(id) {
            guard fileGeneration == generation, let rows = await deleteSessionData(id) else {
                result.completed = false
                break
            }
            result.sessionsDeleted += 1
            result.rowsDeleted += rows
        }

        // 2. Entries without a session, and 3. the old part of open sessions.
        for table in SessionTable.allCases where fileGeneration == generation {
            let boundary = table.hasSQLiteLocalTime ? lastId(of: table, localTimeBefore: cutoffSQLite) : nil
            let timeCondition = table.hasSQLiteLocalTime
                ? (boundary.map { "rowid <= \($0)" } ?? "0")
                : "\(table.localTimeColumn) < ?1"
            // nil = entries without session; ids = open sessions (never their connection record).
            let scopes: [Int64?] = [nil] + (table == .connections ? [] : activeSessionIds.sorted().map { $0 })
            for session in scopes where fileGeneration == generation {
                let filter = session.map { "session_id = \($0)" } ?? "session_id IS NULL"
                guard let deleted = await deleteInBatches(
                    "DELETE FROM \(table.rawValue) WHERE rowid IN (SELECT rowid FROM \(table.rawValue) WHERE \(filter) AND \(timeCondition) LIMIT \(Self.batchSize))",
                    [.text(cutoffISO)]) else { result.completed = false; continue }
                result.rowsDeleted += deleted
                if let session, deleted > 0 { bumpCount(session, table, by: -deleted) }
            }
        }
        if fileGeneration != generation { result.completed = false }
        await reclaimFreePages()
        execute("PRAGMA wal_checkpoint(TRUNCATE)")
        result.bytesAfter = usedBytes()
        return result
    }

    /// Largest id whose local insert time (created_at) is before the cutoff.
    /// Ids grow with insert time, so a binary search over the primary key
    /// replaces a scan of the (unindexed) created_at column.
    private func lastId(of table: SessionTable, localTimeBefore cutoff: String) -> Int64? {
        guard var low = queryInt("SELECT MIN(id) FROM \(table.rawValue)"),
              var high = queryInt("SELECT MAX(id) FROM \(table.rawValue)") else { return nil }
        var answer: Int64?
        while low <= high {
            let mid = low + (high - low) / 2
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "SELECT id, created_at FROM \(table.rawValue) WHERE id >= ?1 ORDER BY id LIMIT 1",
                                     -1, &stmt, nil) == SQLITE_OK else { return answer }
            sqlite3_bind_int64(stmt, 1, mid)
            guard sqlite3_step(stmt) == SQLITE_ROW else {
                high = mid - 1
                continue
            }
            let id = sqlite3_column_int64(stmt, 0)
            let created = Self.text(stmt, 1) ?? ""
            if created < cutoff {
                answer = id
                low = id + 1
            } else {
                high = mid - 1
            }
        }
        return answer
    }

    /// Size limit: deletes the oldest closed sessions until the data fits into
    /// 90 % of `maxBytes`; if open recordings alone are larger, their oldest
    /// entries go (with a note in the session). Data the limit can't free
    /// (connection records, method calls, writes and notes of running
    /// sessions) counts against it; when that alone is too large, nothing is
    /// deleted and `limitUnreachable` is set instead of wiping every
    /// recording on each run.
    @discardableResult
    func trimHistory(toMaxBytes maxBytes: Int64) async -> PurgeResult {
        var result = PurgeResult()
        guard maxBytes > 0, role != .archive, await prepareWrite() else { return result }
        guard !isPurging else {
            result.completed = false
            result.skippedBusy = true
            return result
        }
        isPurging = true
        defer { isPurging = false }
        let generation = fileGeneration
        result.bytesBefore = usedBytes()
        result.bytesAfter = result.bytesBefore
        guard result.bytesBefore > maxBytes else { return result }
        let target = maxBytes / 10 * 9
        guard nonRecordingBytes() < target else {
            result.limitUnreachable = true
            return result
        }
        let oldest = query("SELECT id FROM sessions ORDER BY started_at, id") { sqlite3_column_int64($0, 0) }
        for id in oldest where !activeSessionIds.contains(id) {
            guard fileGeneration == generation else { result.completed = false; break }
            guard usedBytes() > target else { break }
            guard let rows = await deleteSessionData(id) else { result.completed = false; break }
            result.sessionsDeleted += 1
            result.rowsDeleted += rows
        }

        // Open recordings only lose data changes and events; when the rest
        // (log, method calls, writes, NodeSets…) is above the target already,
        // deleting them could not reach it.
        if result.completed, usedBytes() > target,
           let recordingData = pageBytes(ofTables: [SessionTable.dataChanges.rawValue, SessionTable.events.rawValue]),
           usedBytes() - recordingData >= target {
            result.limitUnreachable = true
        }
        var trimmed: [Int64: Int] = [:]
        for table in [SessionTable.dataChanges, .events] where result.completed && !result.limitUnreachable {
            while usedBytes() > target {
                guard fileGeneration == generation else { result.completed = false; break }
                let perSession = query("""
                    SELECT session_id, COUNT(*) FROM (SELECT session_id FROM \(table.rawValue) ORDER BY id LIMIT \(Self.batchSize))
                    GROUP BY session_id
                """) { (Self.int($0, 0), Int(sqlite3_column_int64($0, 1))) }
                guard !perSession.isEmpty else { break }
                var changed = 0
                let ok = inTransaction {
                    guard executeWrite("DELETE FROM \(table.rawValue) WHERE rowid IN (SELECT rowid FROM \(table.rawValue) ORDER BY id LIMIT \(Self.batchSize))")
                    else { return false }
                    changed = Int(sqlite3_changes(db))
                    return true
                }
                guard ok else { result.completed = false; break }
                result.rowsDeleted += changed
                for (session, count) in perSession {
                    bumpCount(session, table, by: -count)
                    if let session { trimmed[session, default: 0] += count }
                }
                execute("PRAGMA wal_checkpoint(PASSIVE)")
                await reclaimFreePages()
                await Task.yield()
            }
        }
        for (session, count) in trimmed where activeSessionIds.contains(session) && fileGeneration == generation {
            // Binary units, like the size picker in Settings (4 GB, not 4.29 GB).
            let limit = ByteCountFormatter.string(fromByteCount: maxBytes, countStyle: .memory)
            _ = executeWrite("INSERT INTO session_log (session_id, timestamp, category, message, details) VALUES (?, ?, 'note', ?, '')",
                             [.int(session), .text(HistoryTimestamp.string(from: clock())),
                              .text(String(localized: "The oldest \(count) entries were deleted to keep the history under \(limit)."))])
            bumpCount(session, .log, by: 1)
        }
        await reclaimFreePages()
        execute("PRAGMA wal_checkpoint(TRUNCATE)")
        result.bytesAfter = usedBytes()
        return result
    }

    /// Converts second-precision timestamps written before schema v3 in
    /// bounded id ranges (the maintenance task calls this until it returns
    /// false). Readers parse both forms meanwhile.
    @discardableResult
    func migrateLegacyTimestamps(maxBatches: Int = .max) async -> Bool {
        guard role != .archive, ensureInitialized() else { return false }
        var batches = 0
        for table in SessionTable.recordingTables {
            let key = "legacy_ts.\(table.rawValue)"
            while batches < maxBatches {
                await awaitMaintenanceGate()
                guard let progress = metaValue(key) else { break }
                let parts = progress.split(separator: "/").compactMap { Int64($0) }
                guard parts.count == 2, parts[0] < parts[1] else {
                    executeWrite("DELETE FROM meta WHERE key = ?", [.text(key)])
                    break
                }
                let upper = min(parts[0] + Int64(Self.batchSize), parts[1])
                let ok = inTransaction {
                    executeWrite(Self.legacyTimestampUpdate(table: table.rawValue, column: "timestamp", idRange: true),
                                 [.int(parts[0]), .int(upper)])
                    && executeWrite("UPDATE meta SET value = ? WHERE key = ?", [.text("\(upper)/\(parts[1])"), .text(key)])
                }
                guard ok else { return true }
                batches += 1
                await afterBatch()
            }
        }
        return batches >= maxBatches
    }

    /// App database: timestamp conversion and the retention policy shortly
    /// after launch, then every hour.
    private func startMaintenanceIfNeeded() {
        guard role == .app, maintenanceTask == nil else { return }
        maintenanceTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            while !Task.isCancelled {
                guard let self else { return }
                await self.runScheduledMaintenance()
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    /// Internal so tests can run one maintenance pass without the timer.
    func runScheduledMaintenance() async {
        await migrateLegacyTimestamps()
        let policy = HistoryRetentionPolicy.load(from: settings)
        guard policy.automatic else { return }
        let result = await enforceRetention(policy)
        if result.sessionsDeleted > 0 || result.rowsDeleted > 0 {
            dbLogger.info("Retention removed \(result.sessionsDeleted) sessions, \(result.rowsDeleted) rows")
            // Never silent: say what went and why.
            alert("retention", title: String(localized: "History cleaned up"),
                  message: String(localized: "\(result.sessionsDeleted) old sessions and \(result.rowsDeleted) entries were deleted by the automatic cleanup (History › Sessions › storage settings)."),
                  isError: false)
        }
        if result.limitUnreachable {
            alert("retention-limit", title: String(localized: "History size limit too small"),
                  message: String(localized: "Data that the size limit can't remove (method calls, writes and notes of running sessions, connection records) already exceeds it, so recordings were kept. Raise the limit."),
                  isError: false)
        }
    }

    /// Cancelling the calling task stops the row counts (see `interruptible`).
    func getDatabaseStats(includeCounts: Bool = true) async -> DatabaseStats {
        var empty = DatabaseStats()
        empty.databasePath = dbPath
        return await interruptible(empty: empty) { databaseStats(includeCounts: includeCounts) }
    }

    private func databaseStats(includeCounts: Bool) -> DatabaseStats {
        var stats = DatabaseStats()
        stats.databasePath = dbPath
        guard ensureInitialized() else { return stats }
        if includeCounts {
            stats.eventCount = Int(queryInt("SELECT COUNT(*) FROM events") ?? 0)
            stats.dataChangeCount = Int(queryInt("SELECT COUNT(*) FROM data_changes") ?? 0)
            stats.connectionCount = Int(queryInt("SELECT COUNT(*) FROM connection_history") ?? 0)
        }
        stats.sessionCount = Int(queryInt("SELECT COUNT(*) FROM sessions") ?? 0)
        let files = fileBytes()
        stats.walBytes = files.wal
        stats.fileSizeBytes = files.main + files.wal + files.shm
        stats.usedBytes = usedBytes()
        let pageSize = queryInt("PRAGMA page_size") ?? 4096
        stats.freeBytes = (queryInt("PRAGMA freelist_count") ?? 0) * pageSize
        return stats
    }
}

/// Stops a read on the database connection from another thread
/// (sqlite3_interrupt is thread-safe). Only the read that registered is
/// interrupted, and only while it runs: a write that follows it on the
/// same connection never is.
private nonisolated final class ReadInterrupter: Sendable {
    private struct State {
        /// Address of the connection handle (a plain value can cross into
        /// the lock; the handle stays open while the read runs).
        var handle: UInt = 0
        var lastToken: UInt64 = 0
        var running: UInt64?
    }

    private let state = Mutex(State())

    func begin(_ handle: OpaquePointer?) -> UInt64 {
        state.withLock { state in
            state.lastToken &+= 1
            state.handle = UInt(bitPattern: handle)
            state.running = state.lastToken
            return state.lastToken
        }
    }

    func end(_ token: UInt64) {
        state.withLock { state in
            guard state.running == token else { return }
            state.running = nil
            state.handle = 0
        }
    }

    func interrupt(_ token: UInt64) {
        state.withLock { state in
            guard state.running == token, let handle = OpaquePointer(bitPattern: state.handle) else { return }
            sqlite3_interrupt(handle)
        }
    }
}

/// One sessions row before its counts are resolved.
private nonisolated struct SessionRowData {
    let id: Int64
    let endpoint: String, started: String, ended: String?, name: String?, notes: String?
    let interrupted: Bool
    let cached: [Int64?]
}

// Stored Types

nonisolated struct StoredEvent: Identifiable, Sendable {
    let id: Int
    let timestamp: String
    let sourceNodeId: String
    let eventType: String?
    let message: String?
    let severity: Int
    var endpointUrl: String? = nil
    var sessionId: Int64? = nil
    /// Local time the client received it (nil in rows before 2.0).
    var receivedAt: String? = nil

    var date: Date? { HistoryTimestamp.date(from: timestamp) }
    var receivedDate: Date? { receivedAt.flatMap(HistoryTimestamp.date(from:)) }
    var cursor: LocalHistoryCursor { LocalHistoryCursor(id: id) }
}

nonisolated struct StoredDataChange: Identifiable, Sendable {
    let id: Int
    let timestamp: String
    let nodeId: String
    let displayName: String?
    let value: String?
    let dataType: String?
    let statusCode: UInt32
    var endpointUrl: String? = nil
    var sessionId: Int64? = nil
    /// Local time the client received it (nil in rows before 2.0).
    var receivedAt: String? = nil
    /// The DataValue's own timestamps (nil when the server sent none, and
    /// in rows before 2.0); `timestamp` is the one the client used.
    var sourceTimestamp: String? = nil
    var serverTimestamp: String? = nil

    var date: Date? { HistoryTimestamp.date(from: timestamp) }
    var receivedDate: Date? { receivedAt.flatMap(HistoryTimestamp.date(from:)) }
    var cursor: LocalHistoryCursor { LocalHistoryCursor(id: id) }
}

nonisolated struct StoredConnection: Identifiable, Sendable {
    let id: Int
    let endpointUrl: String
    let securityMode: String?
    let securityPolicy: String?
    let connectedAt: String?
    let status: String?
    var disconnectedAt: String? = nil
    var sessionId: Int64? = nil

    var connectedDate: Date? { connectedAt.flatMap(HistoryTimestamp.date(from:)) }
    var disconnectedDate: Date? { disconnectedAt.flatMap(HistoryTimestamp.date(from:)) }
}

nonisolated struct StoredMethodCall: Identifiable, Sendable {
    let id: Int
    let timestamp: String
    let methodNodeId: String
    let objectNodeId: String?
    let methodName: String?
    let inputArguments: String?
    let outputArguments: String?
    let statusCode: String?
    let succeeded: Bool
    var endpointUrl: String? = nil
    var sessionId: Int64? = nil

    var date: Date? { HistoryTimestamp.date(from: timestamp) }
    var cursor: LocalHistoryCursor { LocalHistoryCursor(id: id) }
}

nonisolated struct StoredNodeSet: Identifiable, Sendable {
    let id: Int
    let filename: String
    let namespaceUri: String?
    let nodeCount: Int
    let importedAt: String?
}

nonisolated struct StoredDataChangeRow: Sendable {
    let timestamp: Date
    let nodeId: String
    let displayName: String
    let value: String
    let dataType: String
    let statusCode: UInt32
    var sourceTimestamp: Date? = nil
    var serverTimestamp: Date? = nil
}

nonisolated struct StoredEventRow: Sendable {
    let timestamp: Date
    let sourceNodeId: String
    let eventType: String
    let message: String
    let severity: Int
    let fieldsJson: String
}

nonisolated struct StoredSession: Identifiable, Sendable, Hashable {
    let id: Int64
    let endpointUrl: String
    let startedAt: Date
    let endedAt: Date?
    let name: String?
    let notes: String?
    let dataChangeCount: Int
    let eventCount: Int
    let methodCallCount: Int
    let writeCount: Int
    let logCount: Int
    /// The session currently being recorded.
    let isActive: Bool
    /// The app ended while this session recorded; it was closed at the next launch.
    var wasInterrupted: Bool = false

    var totalCount: Int { dataChangeCount + eventCount + methodCallCount + writeCount + logCount }
}

/// One row of a session timeline.
nonisolated struct SessionEntry: Identifiable, Sendable {
    nonisolated enum Kind: String, CaseIterable, Sendable {
        case dataChange = "data"
        case event
        case methodCall = "method"
        case write
        case connection
        case subscription
        case error
        case note

        /// Stored in session_log rather than in its own table.
        var isLogCategory: Bool {
            switch self {
            case .connection, .subscription, .error, .note: return true
            default: return false
            }
        }

        /// Tie-breaker between tables for entries with the same timestamp.
        var timelineRank: Int {
            switch self {
            case .dataChange: return 0
            case .event: return 1
            case .methodCall: return 2
            case .write: return 3
            case .connection, .subscription, .error, .note: return 4
            }
        }
    }

    let kind: Kind
    let rowId: Int64
    let timestamp: Date
    let nodeId: String
    let title: String
    let value: String
    let status: String
    /// Data type, event fields JSON or method outputs.
    let extra: String
    /// Stored timestamp text (the keyset position for paging).
    var rawTimestamp: String = ""
    /// For data changes and events: the time the server delivered (source
    /// time of a value, Time of an event), while `timestamp` is the local
    /// receive time the timeline sorts by.
    var sourceTimestamp: Date? = nil

    var id: String { "\(kind.rawValue)-\(rowId)" }

    var cursor: SessionTimelineCursor {
        SessionTimelineCursor(timestamp: rawTimestamp.isEmpty ? HistoryTimestamp.string(from: timestamp) : rawTimestamp,
                              rank: kind.timelineRank, id: rowId)
    }
}

nonisolated struct DatabaseStats: Sendable {
    var eventCount: Int = 0
    var dataChangeCount: Int = 0
    var connectionCount: Int = 0
    var sessionCount: Int = 0
    /// Database, WAL and shared-memory file together (what the disk holds).
    var fileSizeBytes: Int64 = 0
    var walBytes: Int64 = 0
    /// Pages holding data.
    var usedBytes: Int64 = 0
    /// Free pages inside the file (reused by new data; Optimize returns them).
    var freeBytes: Int64 = 0
    var databasePath: String = ""

    /// Binary units, the same as the size limit it is shown next to, so a
    /// history under the limit never reads as larger than it.
    var fileSizeFormatted: String {
        ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .memory)
    }
}
