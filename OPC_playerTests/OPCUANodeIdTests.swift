import XCTest
@testable import OPC_player

@MainActor
class OPCUANodeIdTests: XCTestCase {

    // Initialization

    func testNumericNodeId() {
        let nodeId = OPCUANodeId(numericId: 85)
        XCTAssertEqual(nodeId.namespaceIndex, 0)
        XCTAssertEqual(nodeId.identifierType, .numeric)
        XCTAssertEqual(nodeId.identifier, "85")
    }

    func testNumericNodeIdWithNamespace() {
        let nodeId = OPCUANodeId(namespaceIndex: 2, numericId: 1001)
        XCTAssertEqual(nodeId.namespaceIndex, 2)
        XCTAssertEqual(nodeId.identifier, "1001")
    }

    func testStringNodeId() {
        let nodeId = OPCUANodeId(stringId: "MyNode")
        XCTAssertEqual(nodeId.identifierType, .string)
        XCTAssertEqual(nodeId.identifier, "MyNode")
    }

    // toString

    func testToStringNumericNs0() {
        let nodeId = OPCUANodeId(numericId: 85)
        XCTAssertEqual(nodeId.toString(), "i=85")
    }

    func testToStringNumericNs2() {
        let nodeId = OPCUANodeId(namespaceIndex: 2, numericId: 1001)
        XCTAssertEqual(nodeId.toString(), "ns=2;i=1001")
    }

    func testToStringString() {
        let nodeId = OPCUANodeId(namespaceIndex: 1, stringId: "Temperature")
        XCTAssertEqual(nodeId.toString(), "ns=1;s=Temperature")
    }

    // Equality & Hashing

    func testEquality() {
        let a = OPCUANodeId(namespaceIndex: 0, numericId: 85)
        let b = OPCUANodeId(namespaceIndex: 0, numericId: 85)
        XCTAssertEqual(a, b)
    }

    func testInequality() {
        let a = OPCUANodeId(numericId: 85)
        let b = OPCUANodeId(numericId: 86)
        XCTAssertNotEqual(a, b)
    }

    func testHashConsistency() {
        let a = OPCUANodeId(namespaceIndex: 2, numericId: 100)
        let b = OPCUANodeId(namespaceIndex: 2, numericId: 100)
        XCTAssertEqual(a.hashValue, b.hashValue)
    }

    // isNull

    func testIsNull() {
        let nodeId = OPCUANodeId(numericId: 0)
        XCTAssertTrue(nodeId.isNull)
    }

    func testIsNotNull() {
        let nodeId = OPCUANodeId(numericId: 85)
        XCTAssertFalse(nodeId.isNull)
    }

    // Well-known IDs

    func testWellKnownIds() {
        XCTAssertEqual(OPCUANodeId.root.identifier, "84")
        XCTAssertEqual(OPCUANodeId.objects.identifier, "85")
        XCTAssertEqual(OPCUANodeId.types.identifier, "86")
        XCTAssertEqual(OPCUANodeId.views.identifier, "87")
        XCTAssertEqual(OPCUANodeId.server.identifier, "2253")
    }

    // Identifiable

    func testIdentifiable() {
        let nodeId = OPCUANodeId(namespaceIndex: 1, numericId: 42)
        XCTAssertEqual(nodeId.id, "ns=1;i=42")
    }

    // Codable

    func testCodableRoundTrip() throws {
        let original = OPCUANodeId(namespaceIndex: 3, stringId: "TestNode")
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(OPCUANodeId.self, from: data)
        XCTAssertEqual(original, decoded)
    }

    // Parse: GUID (g=)

    func testParseGuidRoundTrip() {
        let raw = "ns=2;g=72962B91-FA75-4AE6-8D28-B404DC7DAA39"
        guard let parsed = OPCUANodeId.parse(raw) else {
            return XCTFail("parse returned nil for \(raw)")
        }
        XCTAssertEqual(parsed.identifierType, .guid)
        XCTAssertEqual(parsed.namespaceIndex, 2)
        // toString keeps the g= prefix and namespace, and re-parses to an
        // equal instance (round-trip stable regardless of case normalization).
        XCTAssertTrue(parsed.toString().hasPrefix("ns=2;g="))
        XCTAssertEqual(OPCUANodeId.parse(parsed.toString()), parsed)
    }

    /// The same GUID written in upper and lower case parses to equal NodeIds.
    /// The assertion compares the two forms with *each other*, not with a fixed
    /// canonical spelling, so it holds whichever casing `parse` normalizes to.
    func testParseGuidCaseInsensitiveEquality() {
        let upper = OPCUANodeId.parse("ns=2;g=72962B91-FA75-4AE6-8D28-B404DC7DAA39")
        let lower = OPCUANodeId.parse("ns=2;g=72962b91-fa75-4ae6-8d28-b404dc7daa39")
        guard let upper, let lower else {
            return XCTFail("parse returned nil for a GUID NodeId")
        }
        XCTAssertEqual(upper.identifierType, .guid)
        XCTAssertEqual(lower.identifierType, .guid)
        XCTAssertEqual(upper, lower, "Case-variant GUIDs must normalize to equal NodeIds")
    }

    // Parse: ByteString (b=)

    func testParseByteStringRoundTrip() {
        let raw = "ns=3;b=SGVsbG8="   // Base64 of "Hello"
        guard let parsed = OPCUANodeId.parse(raw) else {
            return XCTFail("parse returned nil for \(raw)")
        }
        XCTAssertEqual(parsed.identifierType, .byteString)
        XCTAssertEqual(parsed.namespaceIndex, 3)
        // The Base64 identifier is kept verbatim, so toString reproduces the
        // canonical input and the value round-trips stably.
        XCTAssertEqual(parsed.toString(), raw)
        XCTAssertEqual(OPCUANodeId.parse(parsed.toString()), parsed)
    }

    // Parse: validation (OPCUANodeId is nonisolated, so no MainActor hop)

    func testParseRejectsMalformedGuid() {
        XCTAssertNil(OPCUANodeId.parse("ns=2;g=not-a-guid"))
        XCTAssertNil(OPCUANodeId.parse("g=72962B91-FA75-4AE6-8D28"))
    }

    func testParseRejectsNonBase64ByteString() {
        XCTAssertNil(OPCUANodeId.parse("ns=3;b=***"))
    }

    func testParseAcceptsBracedGuidAndCanonicalizes() {
        let parsed = OPCUANodeId.parse("ns=2;g={72962b91-fa75-4ae6-8d28-b404dc7daa39}")
        XCTAssertEqual(parsed?.identifier, "72962B91-FA75-4AE6-8D28-B404DC7DAA39")
    }

    // Codable: legacy GUID spellings

    /// Favorites persisted before canonicalization may hold lowercase/braced
    /// GUIDs; decoding must yield the canonical, parse-equal NodeId.
    func testDecodeLegacyGuid_isCanonicalized() throws {
        let legacy = Data("""
            {"namespaceIndex":2,"identifierType":2,"identifier":"{72962b91-fa75-4ae6-8d28-b404dc7daa39}"}
            """.utf8)
        let decoded = try JSONDecoder().decode(OPCUANodeId.self, from: legacy)
        XCTAssertEqual(decoded.identifier, "72962B91-FA75-4AE6-8D28-B404DC7DAA39")
        XCTAssertEqual(decoded, OPCUANodeId.parse("ns=2;g=72962B91-FA75-4AE6-8D28-B404DC7DAA39"))
        XCTAssertEqual(decoded.hashValue,
                       OPCUANodeId.parse("ns=2;g=72962b91-fa75-4ae6-8d28-b404dc7daa39")?.hashValue)
    }

    func testDecodeLegacyFavoriteWithLowercaseGuid() throws {
        let legacy = Data("""
            {"nodeId":{"namespaceIndex":1,"identifierType":2,"identifier":"72962b91-fa75-4ae6-8d28-b404dc7daa39"},
             "displayName":"Legacy","nodeClass":2,"path":"Objects / Legacy"}
            """.utf8)
        let favorite = try JSONDecoder().decode(FavoriteNode.self, from: legacy)
        XCTAssertEqual(favorite.nodeId,
                       OPCUANodeId(namespaceIndex: 1, identifierType: .guid,
                                   identifier: "72962B91-FA75-4AE6-8D28-B404DC7DAA39"))
    }

    func testGuidCreationPathsAreConsistent() throws {
        let viaParse = OPCUANodeId.parse("ns=4;g=72962b91-fa75-4ae6-8d28-b404dc7daa39")
        let viaInit = OPCUANodeId(namespaceIndex: 4, identifierType: .guid,
                                  identifier: " {72962B91-fa75-4AE6-8d28-B404DC7DAA39} ")
        let viaCoding = try JSONDecoder().decode(OPCUANodeId.self,
                                                 from: JSONEncoder().encode(viaInit))
        XCTAssertEqual(viaParse, viaInit)
        XCTAssertEqual(viaInit, viaCoding)
        XCTAssertEqual(Set([viaParse, viaInit, viaCoding]).count, 1)
    }

    // Isolation: encodable off the main actor (drag & drop payload)

    func testDraggableNodeInfo_encodesOffMainActor() async throws {
        let data = try await Task.detached {
            let info = DraggableNodeInfo(
                nodeId: OPCUANodeId(namespaceIndex: 2, stringId: "Pump.Speed"),
                displayName: "Speed",
                nodeClass: .variable
            )
            return try JSONEncoder().encode(info)
        }.value
        let decoded = try JSONDecoder().decode(DraggableNodeInfo.self, from: data)
        XCTAssertEqual(decoded.nodeId, OPCUANodeId(namespaceIndex: 2, stringId: "Pump.Speed"))
        XCTAssertEqual(decoded.opcuaNodeClass, .variable)
    }

    // nsu= and expanded text

    private let namespaces = ["http://opcfoundation.org/UA/", "urn:server", "http://example.org/A;B%/"]

    func testParse_trimsWhitespace() {
        XCTAssertEqual(OPCUANodeId.parse("  ns=2;s=Temp\n"), OPCUANodeId(namespaceIndex: 2, stringId: "Temp"))
    }

    func testParse_namespaceUri() {
        XCTAssertEqual(OPCUANodeId.parse("nsu=urn:server;i=42", namespaces: namespaces),
                       OPCUANodeId(namespaceIndex: 1, numericId: 42))
        XCTAssertEqual(OPCUANodeId.parse("nsu=http://example.org/A%3BB%25/;s=X", namespaces: namespaces),
                       OPCUANodeId(namespaceIndex: 2, stringId: "X"), "';' and '%' are escaped in the URI")
        XCTAssertNil(OPCUANodeId.parse("nsu=urn:unknown;i=1", namespaces: namespaces))
        XCTAssertNil(OPCUANodeId.parse("nsu=urn:server;i=1"), "No resolver: nsu cannot be resolved")
    }

    func testParse_serverIndex() {
        XCTAssertEqual(OPCUANodeId.parse("svr=0;ns=1;i=5"), OPCUANodeId(namespaceIndex: 1, numericId: 5))
        XCTAssertNil(OPCUANodeId.parse("svr=1;ns=1;i=5"), "Other servers are not reachable")
    }

    func testExpandedString_roundTrip() {
        let ids = [OPCUANodeId(namespaceIndex: 2, stringId: "a;b"), OPCUANodeId(namespaceIndex: 1, numericId: 7),
                   OPCUANodeId(numericId: 85)]
        for id in ids {
            let text = id.expandedString(namespaces: namespaces)
            XCTAssertEqual(OPCUANodeId.parse(text, namespaces: namespaces), id, text)
        }
        XCTAssertEqual(OPCUANodeId(numericId: 85).expandedString(namespaces: namespaces), "i=85")
        XCTAssertTrue(OPCUANodeId(namespaceIndex: 1, numericId: 7).expandedString(namespaces: namespaces)
            .hasPrefix("nsu=urn:server;"))
        XCTAssertEqual(OPCUANodeId(namespaceIndex: 9, numericId: 1).expandedString(namespaces: namespaces), "ns=9;i=1",
                       "Unknown index: plain form")
    }
}
