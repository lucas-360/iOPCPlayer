//
//  DatabaseManagerTests.swift
//  OPC_playerTests
//
//  Tests for DatabaseManager actor-isolated SQLite operations.
//  Every test runs against its own temporary database and removes it
//  afterwards; no test touches `DatabaseManager.shared`, which lives in the
//  same sandbox container as the installed app.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
class DatabaseManagerTests: XCTestCase {

    /// Fresh database in a unique temporary folder, closed and deleted
    /// (incl. -wal/-shm) when the test ends.
    private func makeTemporaryDatabase() -> DatabaseManager {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "OPC_playerTests-DB-\(UUID().uuidString)", directoryHint: .isDirectory)
        let db = DatabaseManager(databaseURL: folder.appending(path: "test.sqlite"))
        addTeardownBlock {
            await db.close()
            try? FileManager.default.removeItem(at: folder)
        }
        return db
    }

    // Isolation

    func test_temporaryDatabase_isNotAppDatabase() async {
        let db = makeTemporaryDatabase()
        let stats = await db.getDatabaseStats()
        let appPath = DatabaseManager.defaultDatabaseURL.path(percentEncoded: false)
        let tempPath = FileManager.default.temporaryDirectory.path(percentEncoded: false)
        XCTAssertNotEqual(stats.databasePath, appPath)
        XCTAssertTrue(stats.databasePath.hasPrefix(tempPath))
    }

    // Data Change Storage

    func test_saveDataChangeSync_isReadBack() async {
        let db = makeTemporaryDatabase()
        await db.saveDataChangeSync(
            timestamp: Date(),
            nodeId: "ns=2;i=1001",
            displayName: "TestVariable",
            valueDescription: "42.5",
            dataType: "Double",
            statusCode: 0
        )
        let changes = await db.getDataHistory(forNodeId: "ns=2;i=1001", limit: 10)
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.value, "42.5")
        XCTAssertEqual(changes.first?.displayName, "TestVariable")
    }

    func test_getDataHistory_emptyOnFreshDatabase() async {
        let db = makeTemporaryDatabase()
        let changes = await db.getDataHistory(forNodeId: "ns=2;i=1001", limit: 10)
        XCTAssertTrue(changes.isEmpty)
    }

    // Event Retrieval

    func test_getRecentEvents_emptyOnFreshDatabase() async {
        let db = makeTemporaryDatabase()
        let events = await db.getRecentEvents(limit: 10)
        XCTAssertTrue(events.isEmpty)
    }

    // Connection History

    func test_saveConnectionStart_isReadBack() async {
        let db = makeTemporaryDatabase()
        await db.saveConnectionStart(
            endpointUrl: "opc.tcp://test:4840",
            securityMode: "None",
            securityPolicy: "http://opcfoundation.org/UA/SecurityPolicy#None",
            username: nil
        )
        let connections = await db.getConnectionHistory(limit: 10)
        XCTAssertEqual(connections.count, 1)
        XCTAssertEqual(connections.first?.endpointUrl, "opc.tcp://test:4840")
        XCTAssertEqual(connections.first?.status, "connected")
    }

    // Database Stats

    func test_getDatabaseStats_countsRows() async {
        let db = makeTemporaryDatabase()
        await db.saveDataChangeSync(timestamp: Date(), nodeId: "ns=2;i=1", displayName: "A",
                                    valueDescription: "1", dataType: "Int32", statusCode: 0)
        let stats = await db.getDatabaseStats()
        XCTAssertEqual(stats.eventCount, 0)
        XCTAssertEqual(stats.dataChangeCount, 1)
        XCTAssertEqual(stats.connectionCount, 0)
    }

    func test_close_thenReopenOnNextOperation() async {
        let db = makeTemporaryDatabase()
        await db.saveDataChangeSync(timestamp: Date(), nodeId: "ns=2;i=7", displayName: "B",
                                    valueDescription: "2", dataType: "Int32", statusCode: 0)
        await db.close()
        let changes = await db.getDataHistory(forNodeId: "ns=2;i=7", limit: 10)
        XCTAssertEqual(changes.count, 1, "Data must persist across close/reopen")
    }
}
