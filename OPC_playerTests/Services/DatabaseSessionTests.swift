//
//  DatabaseSessionTests.swift
//  OPC_playerTests
//
//  Session grouping, timeline and export of the local history database
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

final class DatabaseSessionTests: XCTestCase {

    private func makeTemporaryDatabase() -> (DatabaseManager, URL) {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "OPC_playerTests-Session-\(UUID().uuidString)", directoryHint: .isDirectory)
        let db = DatabaseManager(databaseURL: folder.appending(path: "test.sqlite"))
        addTeardownBlock {
            await db.close()
            try? FileManager.default.removeItem(at: folder)
        }
        return (db, folder)
    }

    func test_session_groupsEntriesAndCounts() async throws {
        let (db, _) = makeTemporaryDatabase()
        let started = await db.startSession(endpointUrl: "opc.tcp://plc:4840")
        let sessionId = try XCTUnwrap(started)
        await db.saveDataChangeSync(timestamp: Date(), nodeId: "ns=2;i=1", displayName: "Speed",
                                    valueDescription: "12.5", dataType: "Double", statusCode: 0, session: sessionId)
        // Bad status codes must not trap (UInt32 > Int32.max).
        await db.saveDataChangeSync(timestamp: Date(), nodeId: "ns=2;i=1", displayName: "Speed",
                                    valueDescription: "0", dataType: "Double", statusCode: 0x8034_0000, session: sessionId)
        await db.saveWrite(nodeId: "ns=2;i=2", displayName: "Setpoint", value: "3", dataType: "Int32",
                           succeeded: true, status: "Good", session: sessionId)
        await db.saveLogEntry(category: .note, message: "Started test run", session: sessionId)
        await db.endSession(sessionId)
        // Rows after the session ended belong to no session.
        await db.saveLogEntry(category: .note, message: "outside")

        let sessions = await db.getSessions()
        XCTAssertEqual(sessions.count, 1)
        let session = try XCTUnwrap(sessions.first)
        XCTAssertEqual(session.id, sessionId)
        XCTAssertEqual(session.dataChangeCount, 2)
        XCTAssertEqual(session.writeCount, 1)
        XCTAssertEqual(session.logCount, 1)
        XCTAssertNotNil(session.endedAt)
        XCTAssertFalse(session.isActive)

        let entries = await db.getSessionEntries(sessionId)
        XCTAssertEqual(entries.count, 4)
        XCTAssertTrue(entries.contains { $0.kind == .write && $0.title == "Setpoint" })
        XCTAssertTrue(entries.contains { $0.kind == .dataChange && $0.status == String(UInt32(0x8034_0000)) })

        let writesOnly = await db.getSessionEntries(sessionId, kinds: [.write])
        XCTAssertEqual(writesOnly.map(\.kind), [.write])
    }

    func test_exportSession_csvAndJson() async throws {
        let (db, _) = makeTemporaryDatabase()
        let started = await db.startSession(endpointUrl: "opc.tcp://localhost:4840")
        let sessionId = try XCTUnwrap(started)
        await db.saveLogEntry(category: .note, message: "Value, with \"quotes\"", session: sessionId)
        await db.endSession(sessionId)

        let folder = FileManager.default.temporaryDirectory
        let csvURL = folder.appending(path: "export-\(UUID().uuidString).csv")
        let jsonURL = folder.appending(path: "export-\(UUID().uuidString).json")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: csvURL)
            try? FileManager.default.removeItem(at: jsonURL)
        }

        let written = try await db.exportSession(sessionId, format: .csv, to: csvURL)
        XCTAssertEqual(written, 1)
        let csv = try String(contentsOf: csvURL, encoding: .utf8)
        let header = try XCTUnwrap(csv.split(separator: "\n").first { !$0.hasPrefix("#") })
        XCTAssertEqual(String(header), SessionExportWriter.csvColumns.joined(separator: ","))
        XCTAssertTrue(csv.contains("# endpointUrl: opc.tcp://localhost:4840"))
        XCTAssertTrue(csv.contains("\"Value, with \"\"quotes\"\"\""))

        _ = try await db.exportSession(sessionId, format: .json, to: jsonURL)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any])
        let rows = try XCTUnwrap(object["entries"] as? [[String: String]])
        XCTAssertEqual(rows.first?["kind"], "note")
        let session = try XCTUnwrap(object["session"] as? [String: Any])
        XCTAssertEqual(session["endpointUrl"] as? String, "opc.tcp://localhost:4840")
    }

    func test_deleteSession_removesItsRows() async throws {
        let (db, _) = makeTemporaryDatabase()
        let started = await db.startSession(endpointUrl: "opc.tcp://a:4840")
        let sessionId = try XCTUnwrap(started)
        await db.saveLogEntry(category: .error, message: "boom", session: sessionId)
        await db.endSession(sessionId)
        await db.deleteSession(sessionId)
        let sessions = await db.getSessions()
        XCTAssertTrue(sessions.isEmpty)
        let entries = await db.getSessionEntries(sessionId)
        XCTAssertTrue(entries.isEmpty)
    }

    func test_parallelSessions_keepTheirOwnEntries() async throws {
        let (db, _) = makeTemporaryDatabase()
        let startedA = await db.startSession(endpointUrl: "opc.tcp://plc-a:4840")
        let startedB = await db.startSession(endpointUrl: "opc.tcp://plc-b:4840")
        let first = try XCTUnwrap(startedA)
        let second = try XCTUnwrap(startedB)
        await db.saveLogEntry(category: .note, message: "A", session: first)
        await db.saveLogEntry(category: .note, message: "B1", session: second)
        await db.saveLogEntry(category: .note, message: "B2", session: second)
        await db.endSession(first)

        let sessions = await db.getSessions()
        XCTAssertEqual(sessions.first { $0.id == first }?.isActive, false)
        XCTAssertEqual(sessions.first { $0.id == second }?.isActive, true)
        let entriesA = await db.getSessionEntries(first)
        let entriesB = await db.getSessionEntries(second)
        XCTAssertEqual(entriesA.map(\.title), ["A"])
        XCTAssertEqual(entriesB.count, 2)
        await db.endSession(second)
    }

    func test_backupDatabase_writesCopy() async throws {
        let (db, folder) = makeTemporaryDatabase()
        _ = await db.startSession(endpointUrl: "opc.tcp://a:4840")
        let target = folder.appending(path: "backup.sqlite")
        try await db.backupDatabase(to: target)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path(percentEncoded: false)))
    }
}
