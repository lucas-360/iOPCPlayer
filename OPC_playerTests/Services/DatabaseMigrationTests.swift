//
//  DatabaseMigrationTests.swift
//  OPC_playerTests
//
//  Verifies the schema-v2 migration:
//    * the `username` plaintext column is gone from `connection_history`,
//    * a `username_hash` column exists,
//    * legacy v1 rows survive the table rebuild,
//    * sha256Hex produces correct deterministic 64-hex-char digests.
//
//  Every schema test runs against its own temporary database file (never the
//  app database in the shared sandbox container) and deletes it afterwards.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
import SQLite3
@testable import OPC_player

@MainActor
final class DatabaseMigrationTests: XCTestCase {

    // Helpers

    /// Unique temporary database URL; the folder is removed after the test.
    private func makeTemporaryDatabaseURL() -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "OPC_playerTests-Migration-\(UUID().uuidString)", directoryHint: .isDirectory)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: folder)
        }
        return folder.appending(path: "test.sqlite")
    }

    /// Open the temporary manager and register close() before file removal
    /// (teardown blocks run in reverse registration order).
    private func makeManager(at url: URL) -> DatabaseManager {
        let manager = DatabaseManager(databaseURL: url)
        addTeardownBlock { await manager.close() }
        return manager
    }

    /// Run `body` with a raw SQLite handle on `url` (read-write, create).
    private func withRawDatabase(at url: URL, _ body: (OpaquePointer?) -> Void) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path(percentEncoded: false), &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        body(db)
    }

    private func exec(_ db: OpaquePointer?, _ sql: String,
                      file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK,
                       String(cString: sqlite3_errmsg(db)), file: file, line: line)
    }

    private func columns(of table: String, in db: OpaquePointer?) -> Set<String> {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &stmt, nil) == SQLITE_OK else {
            return []
        }
        var result: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let raw = sqlite3_column_text(stmt, 1) {
                result.insert(String(cString: raw))
            }
        }
        return result
    }

    private func userVersion(of db: OpaquePointer?) -> Int32 {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
        return sqlite3_column_int(stmt, 0)
    }

    // sha256Hex

    func test_sha256Hex_produces_64_hex_chars() {
        let hash = DatabaseManager.sha256Hex("hello")
        XCTAssertEqual(hash.count, 64, "SHA-256 hex must be 64 chars")
        XCTAssertTrue(hash.allSatisfy { $0.isHexDigit }, "Hex output must be [0-9a-f]")
    }

    func test_sha256Hex_known_vector() {
        // Standard test vector for SHA-256("abc")
        let expected = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        XCTAssertEqual(DatabaseManager.sha256Hex("abc"), expected)
    }

    func test_sha256Hex_is_deterministic() {
        let a = DatabaseManager.sha256Hex("operator-42")
        let b = DatabaseManager.sha256Hex("operator-42")
        XCTAssertEqual(a, b)
    }

    func test_sha256Hex_differs_per_input() {
        XCTAssertNotEqual(
            DatabaseManager.sha256Hex("alice"),
            DatabaseManager.sha256Hex("bob"))
    }

    // Schema shape

    /// A fresh database is created directly on schema v2.
    func test_freshDatabase_schema_is_v2() async {
        let url = makeTemporaryDatabaseURL()
        let manager = makeManager(at: url)
        _ = await manager.getConnectionHistory(limit: 1)   // triggers setup
        await manager.close()

        withRawDatabase(at: url) { db in
            let cols = columns(of: "connection_history", in: db)
            XCTAssertFalse(cols.contains("username"),
                           "Plaintext username column must not exist in schema v2.")
            XCTAssertTrue(cols.contains("username_hash"),
                          "username_hash column must be present in schema v2.")
            XCTAssertGreaterThanOrEqual(userVersion(of: db), 2,
                                        "PRAGMA user_version must be >= 2.")
        }
    }

    /// A legacy v1 database (plaintext `username` column) is migrated: the
    /// column is dropped, username_hash added, existing rows are kept.
    func test_legacyV1Database_isMigratedToV2_keepingRows() async {
        let url = makeTemporaryDatabaseURL()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        withRawDatabase(at: url) { db in
            exec(db, """
                CREATE TABLE connection_history (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    endpoint_url TEXT NOT NULL,
                    security_mode TEXT,
                    security_policy TEXT,
                    username TEXT,
                    connected_at TEXT,
                    disconnected_at TEXT,
                    status TEXT
                )
            """)
            exec(db, """
                INSERT INTO connection_history
                    (endpoint_url, security_mode, security_policy, username, connected_at, status)
                VALUES ('opc.tcp://legacy:4840', 'None', 'none', 'operator', '2024-01-01T00:00:00Z', 'connected')
            """)
            exec(db, "PRAGMA user_version = 1")
        }

        let manager = makeManager(at: url)
        let history = await manager.getConnectionHistory(limit: 10)
        await manager.close()

        XCTAssertEqual(history.count, 1, "Legacy row must survive the migration")
        XCTAssertEqual(history.first?.endpointUrl, "opc.tcp://legacy:4840")
        withRawDatabase(at: url) { db in
            let cols = columns(of: "connection_history", in: db)
            XCTAssertFalse(cols.contains("username"), "Plaintext username must be dropped")
            XCTAssertTrue(cols.contains("username_hash"))
            XCTAssertEqual(userVersion(of: db), 4)
        }
    }
}
