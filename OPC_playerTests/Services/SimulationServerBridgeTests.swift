//
//  SimulationServerBridgeTests.swift
//  OPC_playerTests
//
//  The simulation server's bridge directly, with the app's bridge client on
//  a free port: array variables that are modeled without an initial value,
//  and a server that dials the client (reverse connect).
//  Author: Lucas Abdulwahed
//

import Darwin
import XCTest
@testable import OPC_player

@MainActor
final class SimulationServerBridgeTests: XCTestCase {

    private var server: OPCUASimulationServer?
    private var client: OPCUAClient?

    override func tearDown() async throws {
        client?.disconnect()
        client = nil
        server?.stop()
        server = nil
        try await super.tearDown()
    }

    // Array variables without a value

    func test_arrayVariablesWithoutValue_loadAndAcceptWrites() throws {
        let server = OPCUASimulationServer()
        self.server = server
        let dates = OPCNodeId(namespace: 1, stringId: "Rank1.Dates")
        let texts = OPCNodeId(namespace: 1, stringId: "Rank1.Texts")
        let matrix = OPCNodeId(namespace: 1, stringId: "Rank2.Matrix")
        let openMatrix = OPCNodeId(namespace: 1, stringId: "Rank2.OpenMatrix")
        try server.addNode(variable(dates, dataType: 13, valueRank: 1))
        try server.addNode(variable(texts, dataType: 21, valueRank: 1))
        try server.addNode(variable(matrix, dataType: 11, valueRank: 2, dimensions: [2, 3]))
        try server.addNode(variable(openMatrix, dataType: 6, valueRank: 2))
        // An explicit "[]" literal for a matrix has no shape either.
        let emptyLiteralMatrix = OPCNodeId(namespace: 1, stringId: "Rank2.EmptyLiteral")
        let emptyLiteral = variable(emptyLiteralMatrix, dataType: 11, valueRank: 2, dimensions: [2, 2])
        emptyLiteral.value = OPCVariant(array: [] as [NSString], type: .string)
        try server.addNode(emptyLiteral)
        let port = try Self.freePort()
        try server.start(onPort: port)
        XCTAssertEqual(server.loadFailureDescriptions, [], "Array variables without a value must load")

        let client = OPCUAClient()
        self.client = client
        try client.connect(toEndpoint: "opc.tcp://localhost:\(port)")

        // Rank 1: an empty typed array that takes a written array.
        let emptyDates = OPCUAVariant(from: try client.readValue(ofNode: dates).value)
        XCTAssertEqual(emptyDates.builtinType, .dateTime)
        XCTAssertTrue(emptyDates.isArray)
        let written = OPCUAVariant(typedValue: .array([.dateTime(Date(timeIntervalSince1970: 1_767_225_600))]),
                                   type: .dateTime, isArray: true)
        try client.writeValue(written.toObjC(), toNode: dates)
        XCTAssertEqual(OPCUAVariant(from: try client.readValue(ofNode: dates).value).typedValue.arrayCount, 1)
        XCTAssertEqual(OPCUAVariant(from: try client.readValue(ofNode: texts).value).builtinType, .localizedText)

        // Rank 2 with fixed dimensions: a default-filled matrix of that shape.
        let defaultMatrix = OPCUAVariant(from: try client.readValue(ofNode: matrix).value)
        XCTAssertEqual(defaultMatrix.arrayDimensions, [2, 3])
        XCTAssertEqual(defaultMatrix.typedValue.arrayCount, 6)
        let values: [VariantValue] = (0..<6).map { .double(Double($0)) }
        try client.writeValue(OPCUAVariant(typedValue: .array(values), type: .double, isArray: true,
                                           arrayDimensions: [2, 3]).toObjC(), toNode: matrix)

        // Rank 2 with open dimensions: a 1 x 1 matrix (a zero dimension is not
        // decodable) that takes any shape.
        let smallMatrix = OPCUAVariant(from: try client.readValue(ofNode: openMatrix).value)
        XCTAssertEqual(smallMatrix.builtinType, .int32)
        XCTAssertEqual(smallMatrix.arrayDimensions, [1, 1])
        let ints: [VariantValue] = (0..<4).map { .int32(Int32($0)) }
        try client.writeValue(OPCUAVariant(typedValue: .array(ints), type: .int32, isArray: true,
                                           arrayDimensions: [2, 2]).toObjC(), toNode: openMatrix)
        XCTAssertEqual(OPCUAVariant(from: try client.readValue(ofNode: openMatrix).value).arrayDimensions, [2, 2])

        let literalMatrix = OPCUAVariant(from: try client.readValue(ofNode: emptyLiteralMatrix).value)
        XCTAssertEqual(literalMatrix.arrayDimensions, [2, 2])
        XCTAssertEqual(literalMatrix.typedValue.arrayCount, 4)
    }

    // Top-level method

    func test_methodWithoutParent_isCallableOnObjects() throws {
        let server = OPCUASimulationServer()
        self.server = server
        let method = OPCNodeId(namespace: 1, stringId: "TopLevel.Method")
        let descriptor = OPCServerNodeDescriptor()
        descriptor.nodeId = method
        descriptor.browseName = "TopLevelMethod"
        descriptor.displayName = "TopLevelMethod"
        descriptor.nodeClass = .method
        try server.addNode(descriptor)
        let port = try Self.freePort()
        try server.start(onPort: port)
        XCTAssertEqual(server.loadFailureDescriptions, [])

        let client = OPCUAClient()
        self.client = client
        try client.connect(toEndpoint: "opc.tcp://localhost:\(port)")
        // Call only accepts a method its object references with HasComponent.
        let objects = OPCNodeId.objectsFolder()
        let references = try client.browseReferences(of: objects, direction: .forward)
        let link = references.first { $0.nodeId.isEqual(method) }
        XCTAssertEqual(link?.referenceTypeId.isEqual(OPCNodeId(namespace: 0, numericId: 47)), true)
        let result = try client.callMethod(method, onObject: objects, withArguments: [])
        XCTAssertTrue(result.isGood())
    }

    // Reverse connect

    func test_reverseConnect_serverDialsListeningClient() async throws {
        let server = OPCUASimulationServer()
        self.server = server
        let serverPort = try Self.freePort()
        try server.start(onPort: serverPort)
        let listenPort = try Self.freePort()
        let client = OPCUAClient()
        self.client = client

        // The client blocks until a server dials in; the server dials once
        // the client listens (and would retry only every 15 s).
        let connecting = Task.detached {
            try client.connectReverse(onPort: listenPort, listenHosts: ["127.0.0.1"], timeout: 10_000,
                                      expectedServerUri: nil)
        }
        try await Task.sleep(for: .milliseconds(400))
        let handle = try server.addReverseConnect(to: "opc.tcp://127.0.0.1:\(listenPort)")
        XCTAssertNotEqual(handle, 0)
        try await connecting.value
        XCTAssertTrue(client.isConnected)
        let state = try client.readValue(ofNode: OPCNodeId(namespace: 0, numericId: 2259))
        XCTAssertEqual(OPCUAVariant(from: state.value).value as? Int32, 0, "ServerState Running over the reverse channel")
        server.removeReverseConnect(handle)
    }

    func test_reverseConnect_refusesOtherHostsWithoutNetworkAccess() throws {
        let server = OPCUASimulationServer()
        self.server = server
        XCTAssertThrowsError(try server.addReverseConnect(to: "opc.tcp://localhost:4841"), "Not running yet")
        try server.start(onPort: try Self.freePort())
        XCTAssertThrowsError(try server.addReverseConnect(to: "opc.tcp://192.0.2.10:4841"))
        XCTAssertThrowsError(try server.addReverseConnect(to: "not a url"))
    }

    // Helpers

    private func variable(_ nodeId: OPCNodeId, dataType: UInt32, valueRank: Int32,
                          dimensions: [UInt32] = []) -> OPCServerNodeDescriptor {
        let descriptor = OPCServerNodeDescriptor()
        descriptor.nodeId = nodeId
        descriptor.browseName = nodeId.identifier as? String ?? "Variable"
        descriptor.displayName = descriptor.browseName
        descriptor.nodeClass = .variable
        descriptor.parentNodeId = OPCNodeId.objectsFolder()
        descriptor.referenceToParent = OPCNodeId(namespace: 0, numericId: 35)
        descriptor.typeDefinition = OPCNodeId(namespace: 0, numericId: 63)
        descriptor.dataType = OPCNodeId(namespace: 0, numericId: dataType)
        descriptor.valueRank = valueRank
        if !dimensions.isEmpty { descriptor.arrayDimensions = dimensions.map { NSNumber(value: $0) } }
        descriptor.accessLevel = 3
        return descriptor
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

private extension VariantValue {
    var arrayCount: Int? {
        if case .array(let items) = self { items.count } else { nil }
    }
}
