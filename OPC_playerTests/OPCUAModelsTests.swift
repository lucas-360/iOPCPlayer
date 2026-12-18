import XCTest
@testable import OPC_player

@MainActor
class OPCUAModelsTests: XCTestCase {

    // NodeClass

    func testNodeClassDisplayNames() {
        XCTAssertEqual(OPCUANodeClass.object.displayName, String(localized: "Object"))
        XCTAssertEqual(OPCUANodeClass.variable.displayName, String(localized: "Variable"))
        XCTAssertEqual(OPCUANodeClass.method.displayName, String(localized: "Method"))
    }

    func testNodeClassRawValues() {
        XCTAssertEqual(OPCUANodeClass.object.rawValue, 1)
        XCTAssertEqual(OPCUANodeClass.variable.rawValue, 2)
        XCTAssertEqual(OPCUANodeClass.method.rawValue, 4)
        XCTAssertEqual(OPCUANodeClass.objectType.rawValue, 8)
        XCTAssertEqual(OPCUANodeClass.variableType.rawValue, 16)
        XCTAssertEqual(OPCUANodeClass.referenceType.rawValue, 32)
        XCTAssertEqual(OPCUANodeClass.dataType.rawValue, 64)
        XCTAssertEqual(OPCUANodeClass.view.rawValue, 128)
    }

    func testNodeClassIconNames() {
        for nodeClass in OPCUANodeClass.allCases {
            XCTAssertFalse(nodeClass.iconName.isEmpty, "\(nodeClass) should have an icon name")
        }
    }

    // ConnectionState

    func testConnectionStateIsConnected() {
        XCTAssertTrue(OPCUAConnectionState.connected.isConnected)
        XCTAssertFalse(OPCUAConnectionState.disconnected.isConnected)
        XCTAssertFalse(OPCUAConnectionState.connecting.isConnected)
        XCTAssertFalse(OPCUAConnectionState.error("test").isConnected)
    }

    func testConnectionStateEquality() {
        XCTAssertEqual(OPCUAConnectionState.connected, OPCUAConnectionState.connected)
        XCTAssertEqual(OPCUAConnectionState.error("a"), OPCUAConnectionState.error("a"))
        XCTAssertNotEqual(OPCUAConnectionState.error("a"), OPCUAConnectionState.error("b"))
        XCTAssertNotEqual(OPCUAConnectionState.connected, OPCUAConnectionState.disconnected)
    }

    // BuiltinType

    func testBuiltinTypeDisplayNames() {
        XCTAssertEqual(OPCUABuiltinType.boolean.displayName, "Boolean")
        XCTAssertEqual(OPCUABuiltinType.int32.displayName, "Int32")
        XCTAssertEqual(OPCUABuiltinType.string.displayName, "String")
        XCTAssertEqual(OPCUABuiltinType.double.displayName, "Double")
    }

    func testBuiltinTypeAllCases() {
        let rawValues = OPCUABuiltinType.allCases.map { $0.rawValue }
        XCTAssertEqual(rawValues.count, Set(rawValues).count, "BuiltinType should have unique raw values")
    }

    // OPCUAError

    func testErrorDescriptions() {
        // errorDescription comes from the String Catalog and depends on the
        // locale, so the test compares against the same String(localized:)
        // lookup instead of a hard-coded English literal. That still checks
        // that the enum yields the right message in any locale.
        XCTAssertEqual(OPCUAError.notConnected.errorDescription,
                       String(localized: "Not connected to server"))
        XCTAssertTrue(OPCUAError.connectionFailed("timeout").errorDescription?.contains("timeout") ?? false)
    }

    func testErrorRecoverability() {
        XCTAssertFalse(OPCUAError.notConnected.isRecoverable)
        XCTAssertFalse(OPCUAError.initializationFailed("lib missing").isRecoverable)
        XCTAssertTrue(OPCUAError.connectionFailed("timeout").isRecoverable)
        XCTAssertTrue(OPCUAError.browseFailed("denied").isRecoverable)
        XCTAssertTrue(OPCUAError.readFailed("err").isRecoverable)
        XCTAssertTrue(OPCUAError.writeFailed("err").isRecoverable)
    }

    // FavoriteNode Codable

    func testFavoriteNodeCodableRoundTrip() throws {
        let original = FavoriteNode(
            nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 42),
            displayName: "Temperature",
            nodeClass: .variable,
            path: "Objects/Sensors/Temperature"
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(FavoriteNode.self, from: data)

        XCTAssertEqual(decoded.nodeId, original.nodeId)
        XCTAssertEqual(decoded.displayName, original.displayName)
        XCTAssertEqual(decoded.nodeClass, original.nodeClass)
        XCTAssertEqual(decoded.path, original.path)
    }

    // NodeReference

    func testReferenceTypeNames() {
        let organizes = OPCUANodeId(numericId: 35)
        XCTAssertEqual(NodeReference.getReferenceTypeName(organizes), "Organizes")

        let hasComponent = OPCUANodeId(numericId: 47)
        XCTAssertEqual(NodeReference.getReferenceTypeName(hasComponent), "HasComponent")

        let hasProperty = OPCUANodeId(numericId: 46)
        XCTAssertEqual(NodeReference.getReferenceTypeName(hasProperty), "HasProperty")

        let hasTypeDefinition = OPCUANodeId(numericId: 40)
        XCTAssertEqual(NodeReference.getReferenceTypeName(hasTypeDefinition), "HasTypeDefinition")
    }

    func testUnknownReferenceTypeName() {
        let unknown = OPCUANodeId(numericId: 9999)
        XCTAssertEqual(NodeReference.getReferenceTypeName(unknown), "Reference(9999)")
    }

    // Event Severity

    func testEventSeverityLevelClassification() {
        XCTAssertEqual(OPCUAEvent.SeverityLevel.low.rawValue, "Low")
        XCTAssertEqual(OPCUAEvent.SeverityLevel.critical.rawValue, "Critical")
        XCTAssertEqual(OPCUAEvent.SeverityLevel.allCases.count, 5)
    }

    // ConnectionState (localized display names)

    /// `displayName` comes from the String Catalog and depends on the locale,
    /// so the test compares against the same `String(localized:)` lookups (the
    /// English strings act as the catalog keys, mirroring `testErrorDescriptions`)
    /// instead of hard-coded English literals, and the assertions hold in any
    /// locale. The error payload is embedded verbatim and is checked by substring.
    func testConnectionStateDisplayNames_localeRobust() {
        XCTAssertEqual(OPCUAConnectionState.disconnected.displayName,
                       String(localized: "Disconnected"))
        XCTAssertEqual(OPCUAConnectionState.connecting.displayName,
                       String(localized: "Connecting…"))
        XCTAssertEqual(OPCUAConnectionState.connected.displayName,
                       String(localized: "Connected"))
        XCTAssertTrue(OPCUAConnectionState.error("timeout").displayName.contains("timeout"))
    }
}
