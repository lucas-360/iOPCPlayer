//
//  DraggableNodeInfoTests.swift
//  OPC_playerTests
//
//  Tests for DraggableNodeInfo and its Codable/Transferable conformance
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
import UniformTypeIdentifiers
import CoreTransferable
@testable import OPC_player

@MainActor
class DraggableNodeInfoTests: XCTestCase {

    func test_init() {
        let info = DraggableNodeInfo(
            nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 100),
            displayName: "Temperature",
            nodeClass: .variable
        )
        XCTAssertEqual(info.displayName, "Temperature")
        XCTAssertEqual(info.nodeClass, OPCUANodeClass.variable.rawValue)
    }

    func test_opcuaNodeClass() {
        let info = DraggableNodeInfo(
            nodeId: OPCUANodeId(numericId: 1),
            displayName: "Test",
            nodeClass: .method
        )
        XCTAssertEqual(info.opcuaNodeClass, .method)
    }

    func test_opcuaNodeClass_unknownRawValue_isUnspecified() throws {
        // A drag from a newer or foreign payload with a node class this
        // version doesn't know must not crash or pretend to be an object.
        let payload = #"{"nodeId":{"namespaceIndex":1,"identifierType":0,"identifier":"5"},"displayName":"X","nodeClass":999}"#
        let info = try JSONDecoder().decode(DraggableNodeInfo.self, from: Data(payload.utf8))
        XCTAssertEqual(info.opcuaNodeClass, .unspecified)
    }

    func test_codableRoundTrip() throws {
        let original = DraggableNodeInfo(
            nodeId: OPCUANodeId(namespaceIndex: 3, numericId: 500),
            displayName: "Sensor",
            nodeClass: .variable
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(DraggableNodeInfo.self, from: data)
        XCTAssertEqual(decoded.displayName, original.displayName)
        XCTAssertEqual(decoded.nodeClass, original.nodeClass)
        XCTAssertEqual(decoded.nodeId, original.nodeId)
    }

    func test_group_roundTripsAndExpands() throws {
        var info = DraggableNodeInfo(nodeId: OPCUANodeId(namespaceIndex: 1, numericId: 1), displayName: "A", nodeClass: .variable)
        let other = DraggableNodeInfo(nodeId: OPCUANodeId(namespaceIndex: 1, numericId: 2), displayName: "B", nodeClass: .object)
        XCTAssertEqual(info.expanded.map(\.displayName), ["A"])
        info.group = [info, other]
        let decoded = try JSONDecoder().decode(DraggableNodeInfo.self, from: JSONEncoder().encode(info))
        XCTAssertEqual(decoded.expanded.map(\.displayName), ["A", "B"])
        // Payloads without the field (older drags) still decode.
        let legacy = #"{"nodeId":{"namespaceIndex":1,"identifierType":0,"identifier":"5"},"displayName":"X","nodeClass":2}"#
        XCTAssertEqual(try JSONDecoder().decode(DraggableNodeInfo.self, from: Data(legacy.utf8)).expanded.count, 1)
    }

    func test_transferRepresentation_roundTripsBothContentTypes() async throws {
        var info = DraggableNodeInfo(nodeId: OPCUANodeId(namespaceIndex: 1, stringId: "Pose"), displayName: "Pose", nodeClass: .variable)
        info.group = [info, DraggableNodeInfo(nodeId: OPCUANodeId(numericId: 85), displayName: "Objects", nodeClass: .object)]
        for type in [opcuaNodeUTType, UTType.json] {
            let data = try await info.exported(as: type)
            let back = try await DraggableNodeInfo(importing: data, contentType: type)
            XCTAssertEqual(back.expanded.count, 2, "\(type)")
        }
    }
}
