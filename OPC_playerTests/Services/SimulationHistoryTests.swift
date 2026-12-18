//
//  SimulationHistoryTests.swift
//  OPC_playerTests
//
//  Raw HistoryRead against the in-process simulation server. Client writes
//  carry no SourceTimestamp; open62541's memory backend used to refuse every
//  later read with TimestampsToReturn Both (BadTimestampNotSupported). Also:
//  a HistoryUpdate insert followed by a write and a read (crashed the
//  circular backend) and the per-node cap.
//  Author: Lucas Abdulwahed
//

import Darwin
import XCTest
@testable import OPC_player

@MainActor
final class SimulationHistoryTests: XCTestCase {

    private var server: OPCUASimulationServer!
    private var service: OPCUAService!
    private var port: UInt16 = 0

    private static let history = OPCNodeId(namespace: 1, stringId: "Test.History")
    /// History that refuses TimestampsToReturn Both, as some archives do.
    private static let sourceOnlyHistory = OPCNodeId(namespace: 1, stringId: "Test.SourceOnlyHistory")

    private var url: String { "opc.tcp://localhost:\(port)" }

    override func setUp() async throws {
        try await super.setUp()
        server = OPCUASimulationServer()
        try server.addNode(Self.historizingVariable(Self.history, name: "History"))
        let sourceOnly = Self.historizingVariable(Self.sourceOnlyHistory, name: "SourceOnlyHistory")
        sourceOnly.historySourceTimestampsOnly = true
        try server.addNode(sourceOnly)
        port = try Self.freePort()
        try server.start(onPort: port)
        XCTAssertEqual(server.loadFailureDescriptions, [], "Test nodes must load")

        service = OPCUAService(remembersRecordingChoice: false)
        service.persistToDatabase = false
        var config = OPCUAClientConfiguration()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        try await service.connect(to: url, configuration: config)
    }

    override func tearDown() async throws {
        await service?.disconnect()
        service = nil
        server?.stop()
        server = nil
        try await super.tearDown()
    }

    func test_rawHistory_afterClientWritesWithoutSourceTimestamp() async throws {
        let start = Date.now.addingTimeInterval(-5)
        try await writeInt32s([11, 12, 13])
        let node = OPCUANodeId(from: Self.history)

        let result = try await service.readHistoryRawResult(nodeId: node, startTime: start,
                                                            endTime: .now.addingTimeInterval(5))
        let numbers = result.values.compactMap { value -> Int32? in
            if case .int32(let number) = value.value.typedValue { number } else { nil }
        }
        XCTAssertEqual(numbers, [11, 12, 13])
        XCTAssertFalse(result.moreDataAvailable)
        // The server stamps both timestamps on stored values, so the first
        // request (Both) succeeds and no fallback to Source was needed.
        for value in result.values {
            XCTAssertNotNil(value.sourceTimestamp)
            XCTAssertNotNil(value.serverTimestamp)
        }
    }

    func test_rawHistory_fallsBackToSourceTimestampsWhenBothIsRefused() async throws {
        let start = Date.now.addingTimeInterval(-5)
        try await writeInt32s([21, 22], to: Self.sourceOnlyHistory)
        let node = OPCUANodeId(from: Self.sourceOnlyHistory)

        // The first request (Both) gets BadTimestampNotSupported; the client
        // repeats it with Source instead of failing.
        let result = try await service.readHistoryRawResult(nodeId: node, startTime: start,
                                                            endTime: .now.addingTimeInterval(5))
        let numbers = result.values.compactMap { value -> Int32? in
            if case .int32(let number) = value.value.typedValue { number } else { nil }
        }
        XCTAssertEqual(numbers, [21, 22])
        XCTAssertFalse(result.moreDataAvailable)
        for value in result.values { XCTAssertNotNil(value.sourceTimestamp) }
    }

    func test_rawHistory_includesValuesInsertedWithHistoryUpdate() async throws {
        let node = OPCUANodeId(from: Self.history)
        let older = Date.now.addingTimeInterval(-60)
        try await service.historyUpdateInsert(nodeId: node, value: OPCUAVariant(typedValue: .int32(7), type: .int32),
                                              sourceTime: older)
        try await writeInt32s([8])

        let result = try await service.readHistoryRawResult(nodeId: node, startTime: older.addingTimeInterval(-1),
                                                            endTime: .now.addingTimeInterval(5))
        let numbers = result.values.compactMap { value -> Int32? in
            if case .int32(let number) = value.value.typedValue { number } else { nil }
        }
        XCTAssertEqual(numbers, [7, 8])
    }

    func test_rawHistory_staysBoundedAndKeepsTheNewestValues() async throws {
        let start = Date.now.addingTimeInterval(-5)
        try await writeInt32s(Array(1...1050), pause: .zero)
        let node = OPCUANodeId(from: Self.history)

        let result = try await service.readHistoryRawResult(nodeId: node, startTime: start,
                                                            endTime: .now.addingTimeInterval(5), maxValues: 5000)
        let numbers = result.values.compactMap { value -> Int32? in
            if case .int32(let number) = value.value.typedValue { number } else { nil }
        }
        // At most 1000 per node; the oldest go first, a tenth at a time.
        XCTAssertLessThanOrEqual(numbers.count, 1000)
        XCTAssertGreaterThanOrEqual(numbers.count, 900)
        XCTAssertEqual(numbers.last, 1050)
        XCTAssertEqual(numbers, numbers.sorted())
    }

    // Helpers

    /// Writes through a plain client: open62541 sends no SourceTimestamp.
    private func writeInt32s(_ values: [Int32], to node: OPCNodeId = SimulationHistoryTests.history,
                             pause: Duration = .milliseconds(20)) async throws {
        let client = OPCUAClient()
        defer { client.disconnect() }
        try client.connect(toEndpoint: url)
        for value in values {
            try client.writeValue(OPCVariant(int32: value), toNode: node)
            if pause > .zero { try await Task.sleep(for: pause) }
        }
    }

    private static func historizingVariable(_ nodeId: OPCNodeId, name: String) -> OPCServerNodeDescriptor {
        let descriptor = OPCServerNodeDescriptor()
        descriptor.nodeId = nodeId
        descriptor.browseName = name
        descriptor.browseNameNamespace = 1
        descriptor.displayName = name
        descriptor.nodeClass = .variable
        descriptor.parentNodeId = OPCNodeId.objectsFolder()
        descriptor.referenceToParent = OPCNodeId(namespace: 0, numericId: 35)
        descriptor.typeDefinition = OPCNodeId(namespace: 0, numericId: 63)
        descriptor.dataType = OPCNodeId(namespace: 0, numericId: 6)
        descriptor.valueRank = -1
        descriptor.accessLevel = 0x0F
        descriptor.historizing = true
        return descriptor
    }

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
