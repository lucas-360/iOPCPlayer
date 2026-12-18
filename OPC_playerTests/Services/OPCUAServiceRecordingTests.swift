//
//  OPCUAServiceRecordingTests.swift
//  OPC_playerTests
//
//  OPCUAService against the in-process simulation server on a free port,
//  recording into a temporary database: how recording sessions and the
//  connection record end (recording stopped, disconnected, lost), and the
//  type registry's handling of a new session (sessionRestored, then the
//  sessionGeneration bump is not handled a second time).
//  Author: Lucas Abdulwahed
//

import Darwin
import XCTest
@testable import OPC_player

@MainActor
final class OPCUAServiceRecordingTests: XCTestCase {

    private var server: OPCUASimulationServer!
    private var service: OPCUAService!
    private var database: DatabaseManager!
    private var port: UInt16 = 0

    override func setUp() async throws {
        try await super.setUp()
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "OPC_playerTests-Recording-\(UUID().uuidString)", directoryHint: .isDirectory)
        let db = DatabaseManager(databaseURL: folder.appending(path: "test.sqlite"))
        database = db
        addTeardownBlock {
            await db.close()
            try? FileManager.default.removeItem(at: folder)
        }
        server = OPCUASimulationServer()
        port = try Self.freePort()
        try server.start(onPort: port)
        service = TestEnvironment.service(database: db)
        service.persistToDatabase = false
    }

    override func tearDown() async throws {
        await service?.disconnect()
        service = nil
        server?.stop()
        server = nil
        database = nil
        try await super.tearDown()
    }

    // Recording end reasons

    func test_recordingStartedLater_stopped_thenDisconnected() async throws {
        try await connect()
        let before = await database.getConnectionHistory()
        XCTAssertTrue(before.isEmpty, "No connection record while nothing is recorded")

        service.persistToDatabase = true
        try await waitUntil { self.service.recordingSessionId != nil }
        let first = try XCTUnwrap(service.recordingSessionId)
        let record = try await connectionRecord { $0.sessionId == first }
        XCTAssertEqual(record.status, "connected")

        service.persistToDatabase = false
        try await waitUntilAsync { await self.database.getSession(first)?.endedAt != nil }
        let afterStop = try await connectionRecord { $0.id == record.id }
        XCTAssertEqual(afterStop.status, "connected", "Only the recording stopped")
        XCTAssertNil(afterStop.disconnectedAt)

        // Recording again moves the open record to the new session.
        service.persistToDatabase = true
        try await waitUntil { self.service.recordingSessionId != nil }
        let second = try XCTUnwrap(service.recordingSessionId)
        XCTAssertNotEqual(first, second)
        _ = try await connectionRecord { $0.id == record.id && $0.sessionId == second }

        await service.disconnect()
        let ended = try await connectionRecord { $0.id == record.id }
        XCTAssertEqual(ended.status, SessionEndReason.disconnected.rawValue)
        XCTAssertNotNil(ended.disconnectedAt)
        let secondSession = await database.getSession(second)
        XCTAssertNotNil(secondSession?.endedAt)
        let history = await database.getConnectionHistory()
        XCTAssertEqual(history.count, 1, "One record per connection")
    }

    func test_disconnectWithoutRecording_leavesNoRecord() async throws {
        try await connect()
        await service.disconnect()
        let history = await database.getConnectionHistory()
        XCTAssertTrue(history.isEmpty)
    }

    func test_outage_endsAsLost_andResumeStartsNewRecord() async throws {
        service.persistToDatabase = true
        try await connect()
        try await waitUntil { self.service.recordingSessionId != nil }
        let first = try XCTUnwrap(service.recordingSessionId)
        let lostRecord = try await connectionRecord { $0.sessionId == first }

        service.endRecordingAfterOutage()
        try await waitUntilAsync { await self.database.getSession(first)?.endedAt != nil }
        XCTAssertNil(service.recordingSessionId)
        let lost = try await connectionRecord { $0.id == lostRecord.id }
        XCTAssertEqual(lost.status, SessionEndReason.connectionLost.rawValue)

        service.resumeRecordingAfterOutage()
        try await waitUntil { self.service.recordingSessionId != nil }
        let second = try XCTUnwrap(service.recordingSessionId)
        let resumed = try await connectionRecord { $0.sessionId == second }
        XCTAssertNotEqual(resumed.id, lostRecord.id, "A new record after the outage")
        XCTAssertEqual(resumed.status, "connected")

        await service.disconnect()
        let ended = try await connectionRecord { $0.id == resumed.id }
        XCTAssertEqual(ended.status, SessionEndReason.disconnected.rawValue)
        let stillLost = try await connectionRecord { $0.id == lostRecord.id }
        XCTAssertEqual(stillLost.status, SessionEndReason.connectionLost.rawValue, "An ended record stays as it ended")
    }

    // Type registry and new sessions

    func test_sessionRestored_keepsOrDropsDefinitions() {
        let registry = CustomTypeRegistry()
        registry.attach(service)
        let ua = "http://opcfoundation.org/UA/"
        registry.register(Self.definition("ns=1;i=5000"))

        let generation = registry.generation
        registry.sessionRestored(oldNamespaces: [ua, "urn:a"], newNamespaces: [ua, "urn:a"])
        XCTAssertNotNil(registry.definition(for: "ns=1;i=5000"), "Same namespace table: types stay")
        XCTAssertEqual(registry.generation, generation + 1)

        registry.sessionRestored(oldNamespaces: [ua, "urn:a"], newNamespaces: [ua, "urn:b"])
        XCTAssertNil(registry.definition(for: "ns=1;i=5000"), "ns=1 means another namespace now")

        registry.register(Self.definition("ns=1;i=5000"))
        registry.sessionRestored(oldNamespaces: [ua, "urn:a"], newNamespaces: nil)
        XCTAssertNil(registry.definition(for: "ns=1;i=5000"), "An unreadable table counts as changed")
    }

    func test_newSession_registryHandlesTheReconnectOnce() async throws {
        try await connect()
        let registry = service.typeRegistry
        registry.register(Self.definition("ns=1;i=5000"))
        let sessionGeneration = service.sessionGeneration
        let before = registry.generation

        // A new server instance: new session, restore pass, then the bump.
        server.stop()
        try await waitUntil { self.service.isReconnecting }
        server = OPCUASimulationServer()
        try server.start(onPort: port)
        try await waitUntil { self.service.sessionGeneration > sessionGeneration }

        let afterRestore = registry.generation
        XCTAssertGreaterThan(afterRestore, before, "The restore pass told the registry")
        XCTAssertNotNil(registry.definition(for: "ns=1;i=5000"), "Same namespace table: types stay")
        // A second handling would read the NamespaceArray and bump again.
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(registry.generation, afterRestore, "The sessionGeneration bump is not handled twice")
    }

    // Helpers

    private func connect() async throws {
        var config = OPCUAClientConfiguration()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        try await service.connect(to: "opc.tcp://localhost:\(port)", configuration: config)
    }

    private static func definition(_ id: String) -> CustomDataTypeDefinition {
        let field = CustomDataTypeDefinition.Field(name: "A", dataTypeId: "i=6", valueRank: -1, arrayDimensions: [],
                                                   maxStringLength: 0, isOptional: false, description: "")
        return CustomDataTypeDefinition(dataTypeId: id, name: "Point", kind: .structure, encodingId: id + "_bin",
                                        baseDataTypeId: "i=22", fields: [field], enumFields: [])
    }

    /// The connection record matching `predicate` once it is written.
    private func connectionRecord(_ predicate: @escaping (StoredConnection) -> Bool) async throws -> StoredConnection {
        var found: StoredConnection?
        try await waitUntilAsync {
            found = await self.database.getConnectionHistory().first(where: predicate)
            return found != nil
        }
        return try XCTUnwrap(found)
    }

    private func waitUntil(timeout: Duration = .seconds(30), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Condition not met in time") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func waitUntilAsync(timeout: Duration = .seconds(10), _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { return XCTFail("Condition not met in time") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// A port the kernel just handed out (bound to 0, then released).
    private static func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw XCTSkip("No socket available") }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else { throw XCTSkip("Could not reserve a port") }
        return UInt16(bigEndian: addr.sin_port)
    }
}
