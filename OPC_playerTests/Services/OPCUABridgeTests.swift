//
//  OPCUABridgeTests.swift
//  OPC_playerTests
//
//  The ObjC++ bridge against the in-process simulation server on a free
//  port: lossless value conversion in both directions (typed arrays,
//  matrices, NodeId/LocalizedText/Guid scalars), node attributes incl.
//  UserAccessLevel, browse semantics, status names and errors carrying the
//  UA status code. Plus the strict NodeId parser without a server.
//  Author: Lucas Abdulwahed
//

import Darwin
import XCTest
@testable import OPC_player

@MainActor
final class OPCUABridgeTests: XCTestCase {

    private var server: OPCUASimulationServer!
    private var client: OPCUAClient!

    private static let dateArray = OPCNodeId(namespace: 1, stringId: "Test.DateArray")
    private static let textArray = OPCNodeId(namespace: 1, stringId: "Test.TextArray")
    private static let guidValue = OPCNodeId(namespace: 1, stringId: "Test.Guid")
    private static let nodeIdValue = OPCNodeId(namespace: 1, stringId: "Test.NodeId")
    private static let matrix = OPCNodeId(namespace: 1, stringId: "Test.Matrix")
    private static let int64Value = OPCNodeId(namespace: 1, stringId: "Test.Int64")
    private static let anyValue = OPCNodeId(namespace: 1, stringId: "Test.Any")
    private static let currentTime = OPCNodeId(namespace: 0, numericId: 2258)

    override func setUp() async throws {
        try await super.setUp()
        server = OPCUASimulationServer()
        // ValueRank Any (-2): the simulation server rejects array variables
        // without an initial value, and the shape checks under test are the
        // bridge's own anyway.
        try addVariable(Self.dateArray, dataType: 13, valueRank: -2)
        try addVariable(Self.textArray, dataType: 21, valueRank: -2)
        try addVariable(Self.guidValue, dataType: 14, valueRank: -1)
        try addVariable(Self.nodeIdValue, dataType: 17, valueRank: -1)
        try addVariable(Self.matrix, dataType: 11, valueRank: -2)
        try addVariable(Self.int64Value, dataType: 8, valueRank: -1)
        try addVariable(Self.anyValue, dataType: 24, valueRank: -2)
        let port = try Self.freePort()
        try server.start(onPort: port)
        XCTAssertEqual(server.loadFailureDescriptions, [], "Test nodes must load")
        client = OPCUAClient()
        try client.connect(toEndpoint: "opc.tcp://localhost:\(port)")
    }

    override func tearDown() async throws {
        client?.disconnect()
        client = nil
        server?.stop()
        server = nil
        try await super.tearDown()
    }

    // Writing and reading back

    func test_dateTimeArray_roundTripsTyped() throws {
        let first = Date(timeIntervalSince1970: 1_767_225_600.25)
        let second = Date(timeIntervalSince1970: 1_767_312_000.5)
        let written = OPCUAVariant(typedValue: .array([.dateTime(first), .dateTime(second)]),
                                   type: .dateTime, isArray: true)
        try client.writeValue(written.toObjC(), toNode: Self.dateArray)

        let read = OPCUAVariant(from: try client.readValue(ofNode: Self.dateArray).value)
        XCTAssertEqual(read.builtinType, .dateTime, "Read back as DateTime[], not Variant[]")
        guard case .array(let items) = read.typedValue, items.count == 2,
              case .dateTime(let a) = items[0], case .dateTime(let b) = items[1] else {
            return XCTFail("Expected two DateTime elements, got \(read.typedValue)")
        }
        XCTAssertEqual(a.timeIntervalSince1970, first.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(b.timeIntervalSince1970, second.timeIntervalSince1970, accuracy: 0.001)

        // Written back unchanged: the typed array survives the round trip.
        try client.writeValue(read.toObjC(), toNode: Self.dateArray)
    }

    func test_localizedTextArray_keepsLocales() throws {
        let values = [OPCLocalizedText(locale: "de", text: "Hallo"), OPCLocalizedText(locale: "en", text: "Hello")]
        try client.writeValue(OPCVariant(array: values, type: .localizedText), toNode: Self.textArray)

        let read = try XCTUnwrap(client.readValue(ofNode: Self.textArray).value)
        XCTAssertEqual(read.builtinType, .localizedText)
        let texts = try XCTUnwrap(read.arrayValue() as? [OPCLocalizedText])
        XCTAssertEqual(texts.map(\.locale), ["de", "en"])
        XCTAssertEqual(texts.map(\.text), ["Hallo", "Hello"])
        // The Swift model shows the text (description), not an object address.
        XCTAssertEqual(OPCUAVariant(from: read).description, "[Hallo, Hello]")
    }

    func test_guidScalar_isWrittenAsGuid() throws {
        let guid = "72962B91-FA75-4AE6-8D28-B404DC7DAF63"
        try client.writeValue(OPCUAVariant(typedValue: .guid(guid.lowercased()), type: .guid).toObjC(),
                              toNode: Self.guidValue)
        let read = OPCUAVariant(from: try client.readValue(ofNode: Self.guidValue).value)
        guard case .guid(let text) = read.typedValue else { return XCTFail("Got \(read.typedValue)") }
        XCTAssertEqual(text, guid)
    }

    func test_nodeIdScalar_keepsByteStringAndSemicolons() throws {
        for text in ["ns=2;b=AQID", "ns=3;s=\"DB1\".\"a;b\"", "g=72962B91-FA75-4AE6-8D28-B404DC7DAF63"] {
            try client.writeValue(OPCUAVariant(typedValue: .nodeId(text), type: .nodeId).toObjC(),
                                  toNode: Self.nodeIdValue)
            let read = OPCUAVariant(from: try client.readValue(ofNode: Self.nodeIdValue).value)
            guard case .nodeId(let back) = read.typedValue else { return XCTFail("Got \(read.typedValue)") }
            XCTAssertEqual(back, text, "Displayed NodeId must write back to the same bytes")
        }
    }

    func test_matrix_keepsArrayDimensions() throws {
        let values: [VariantValue] = (0..<6).map { .double(Double($0)) }
        let matrix = OPCUAVariant(typedValue: .array(values), type: .double, isArray: true, arrayDimensions: [2, 3])
        try client.writeValue(matrix.toObjC(), toNode: Self.matrix)

        let read = OPCUAVariant(from: try client.readValue(ofNode: Self.matrix).value)
        XCTAssertEqual(read.arrayDimensions, [2, 3])
        guard case .array(let items) = read.typedValue else { return XCTFail("Got \(read.typedValue)") }
        XCTAssertEqual(items.count, 6)

        // Written back as read: the shape travels again.
        try client.writeValue(read.toObjC(), toNode: Self.matrix)
        XCTAssertEqual(OPCUAVariant(from: try client.readValue(ofNode: Self.matrix).value).arrayDimensions, [2, 3])
        // A shape that does not match the element count is refused before sending.
        let wrongShape = OPCUAVariant(typedValue: .array(values), type: .double, isArray: true, arrayDimensions: [4, 4])
        XCTAssertThrowsError(try client.writeValue(wrongShape.toObjC(), toNode: Self.matrix)) { error in
            XCTAssertEqual((error as NSError).domain, OPCUABridgeErrorDomain)
        }
    }

    func test_unencodableValues_failWithoutWriting() throws {
        // Nothing to write: no empty Variant reaches the server.
        XCTAssertThrowsError(try client.writeValue(OPCUAVariant(typedValue: .null, type: .double).toObjC(),
                                                   toNode: Self.matrix)) { error in
            XCTAssertEqual((error as NSError).domain, OPCUABridgeErrorDomain)
            XCTAssertEqual((error as NSError).code, OPCUAErrorCode.invalidArgument.rawValue)
        }
        // Text is no DateTime, an out-of-range number is no Byte, "i=abc" is no NodeId.
        let invalid: [OPCVariant] = [
            OPCVariant(value: "tomorrow", builtinType: .dateTime, isArray: false),
            OPCVariant(value: NSNumber(value: 300), builtinType: .byte, isArray: false),
            try OPCUAVariant(typedValue: .nodeId("i=abc"), type: .nodeId).toObjC(),
            OPCVariant(array: ["not a date"], type: .dateTime)
        ]
        for variant in invalid {
            XCTAssertThrowsError(try client.writeValue(variant, toNode: Self.dateArray)) { error in
                XCTAssertEqual((error as NSError).domain, OPCUABridgeErrorDomain, "\(variant)")
            }
        }
    }

    func test_integerConversion_checksRangeOnIntegersAndRejectsFractions() throws {
        // Exact limits pass (Int64.max as a double would round up to 2^63).
        for (value, expected) in [(NSNumber(value: Int64.max), Int64.max), (NSNumber(value: Int64.min), Int64.min),
                                  (NSNumber(value: 4.0), 4)] {
            try client.writeValue(OPCVariant(value: value, builtinType: .int64, isArray: false), toNode: Self.int64Value)
            let read = OPCUAVariant(from: try client.readValue(ofNode: Self.int64Value).value)
            guard case .int64(let got) = read.typedValue else { return XCTFail("Expected Int64, got \(read.typedValue)") }
            XCTAssertEqual(got, expected, "\(value)")
        }
        // 2^63 (unsigned or double), UInt64.max, a fraction and a negative
        // unsigned value fail in the bridge instead of wrapping or truncating.
        let invalid: [(NSNumber, OPCBuiltinType)] = [
            (NSNumber(value: UInt64(1) << 63), .int64),
            (NSNumber(value: UInt64.max), .int64),
            (NSNumber(value: 9_223_372_036_854_775_808.0), .int64),
            (NSNumber(value: 1.5), .int64),
            (NSNumber(value: -1), .uInt32),
            (NSNumber(value: Double.nan), .int32)
        ]
        for (value, type) in invalid {
            XCTAssertThrowsError(try client.writeValue(OPCVariant(value: value, builtinType: type, isArray: false),
                                                       toNode: Self.int64Value), "\(value) as \(type.rawValue)") { error in
                XCTAssertEqual((error as NSError).domain, OPCUABridgeErrorDomain, "\(value)")
            }
        }
        let unchanged = OPCUAVariant(from: try client.readValue(ofNode: Self.int64Value).value)
        guard case .int64(let last) = unchanged.typedValue else { return XCTFail("Expected Int64") }
        XCTAssertEqual(last, 4, "Nothing reached the server")
    }

    func test_variantArrayOfExtensionObjects_staysVariantArray() throws {
        let body = Data([1, 2, 3])
        let elements = (0..<2).map { _ in
            OPCVariant(extensionObject: OPCExtensionObject(typeId: OPCNodeId(namespace: 1, numericId: 5001),
                                                           body: body, isXml: false))
        }
        try client.writeValue(OPCVariant(array: elements, type: .variant), toNode: Self.anyValue)
        let first = try XCTUnwrap(client.readValue(ofNode: Self.anyValue).value)
        XCTAssertEqual(first.builtinType, .variant, "Written as Variant[]")
        XCTAssertTrue(first.isArray)

        // Read, then write back unchanged: the wire type must not turn into
        // ExtensionObject[] just because every element is one.
        try client.writeValue(first, toNode: Self.anyValue)
        let second = try XCTUnwrap(client.readValue(ofNode: Self.anyValue).value)
        XCTAssertEqual(second.builtinType, .variant)
        XCTAssertEqual((second.value as? [Any])?.count, 2)
    }

    // Node attributes

    func test_readNodeInfo_ofUnknownNode_isAnError() {
        XCTAssertThrowsError(try client.readNodeInfo(OPCNodeId(namespace: 0, numericId: 999_999))) { error in
            XCTAssertEqual(OPCUAStatusCode(error: error)?.code, 0x8034_0000)
            XCTAssertEqual((error as NSError).domain, OPCUAErrorDomain)
        }
    }

    func test_readNodeInfo_fillsTypeAndAccessAttributes() throws {
        let abstractType = OPCUANodeInfo(from: try client.readNodeInfo(OPCNodeId(namespace: 0, numericId: 24)))
        XCTAssertTrue(abstractType.isAbstract, "BaseDataType is abstract")
        XCTAssertTrue(abstractType.reportedAttributes.contains(8))

        let references = OPCUANodeInfo(from: try client.readNodeInfo(OPCNodeId(namespace: 0, numericId: 31)))
        XCTAssertNotNil(references.symmetric, "ReferenceType reports Symmetric")

        let server = OPCUANodeInfo(from: try client.readNodeInfo(OPCNodeId.serverNode()))
        XCTAssertNotNil(server.eventNotifier, "The Server object reports EventNotifier")

        let time = OPCUANodeInfo(from: try client.readNodeInfo(Self.currentTime))
        XCTAssertTrue(time.isReadable)
        XCTAssertFalse(time.isWritable)
        XCTAssertTrue(time.hasUserAccessLevel)
        XCTAssertTrue(time.reportedAttributes.contains(17))
        XCTAssertFalse(time.reportedAttributes.contains(21), "Executable is no Variable attribute")
    }

    func test_isWritable_usesUserAccessLevel() throws {
        let writable = OPCUANodeInfo(from: try client.readNodeInfo(Self.matrix))
        XCTAssertTrue(writable.isWritableByServer)
        XCTAssertEqual(writable.isWritable, writable.userAccessLevel & 0x02 != 0,
                       "Writability follows UserAccessLevel, not AccessLevel alone")

        // The simulation server reports UserAccessLevel == AccessLevel, so the
        // AND only shows with attributes that differ.
        let readOnlyUser = OPCNodeInfo(variableWith: Self.matrix, accessLevel: 3, userAccessLevel: 1)
        XCTAssertTrue(readOnlyUser.isWritableByAccessLevel())
        XCTAssertFalse(readOnlyUser.isWritable(), "The user may not write")
        XCTAssertTrue(readOnlyUser.isReadable())
        let model = OPCUANodeInfo(from: readOnlyUser)
        XCTAssertTrue(model.isWritableByServer)
        XCTAssertFalse(model.isWritable)

        let noUserLevel = OPCNodeInfo(variableWith: Self.matrix, accessLevel: 3, userAccessLevel: nil)
        XCTAssertFalse(noUserLevel.hasUserAccessLevel())
        XCTAssertTrue(noUserLevel.isWritable(), "AccessLevel alone when UserAccessLevel is not reported")

        let noUserRead = OPCNodeInfo(variableWith: Self.matrix, accessLevel: 1, userAccessLevel: 2)
        XCTAssertFalse(noUserRead.isReadable())
        XCTAssertFalse(noUserRead.isWritable(), "UserAccessLevel cannot grant what AccessLevel lacks")
    }

    func test_nodeDescription_isNilWhenNotReported() throws {
        // A Variable has a Description attribute; the bridge only marks it
        // reported when the server returned it Good.
        let info = try client.readNodeInfo(Self.currentTime)
        XCTAssertEqual(OPCUANodeInfo(from: info).reportedAttributes.contains(5), info.nodeDescription != nil)
        let bare = OPCUANodeInfo(from: OPCNodeInfo(variableWith: Self.matrix, accessLevel: 1, userAccessLevel: nil))
        XCTAssertFalse(bare.reportedAttributes.contains(5))
    }

    // Browse

    func test_browseReferences_includeNonHierarchical_childrenDoNot() throws {
        let references = try client.browseReferences(of: Self.currentTime, direction: .forward)
        XCTAssertTrue(references.contains { $0.referenceTypeId.isEqual(OPCNodeId(namespace: 0, numericId: 40)) },
                      "HasTypeDefinition must be listed in the References panel")
        let children = try client.browseChildren(of: Self.currentTime)
        XCTAssertFalse(children.contains { $0.referenceTypeId.isEqual(OPCNodeId(namespace: 0, numericId: 40)) },
                       "Type definitions are no tree children")
    }

    func test_browseAll_withLimit_reportsTruncation() throws {
        let description = OPCBrowseDescription(nodeId: OPCNodeId(namespace: 0, numericId: 2253))
        description.referenceTypeId = OPCNodeId(namespace: 0, numericId: 31)
        let all = try client.browseAll(description, maxReferences: 0)
        XCTAssertFalse(all.truncated)
        XCTAssertNil(all.continuationPoint)
        XCTAssertGreaterThan(all.references.count, 2)
        let limited = try client.browseAll(description, maxReferences: 2)
        XCTAssertTrue(limited.truncated)
        XCTAssertEqual(limited.references.count, 2)
        XCTAssertNil(limited.continuationPoint)
    }

    func test_browseAll_followsAndReleasesContinuationPoints() throws {
        let description = OPCBrowseDescription(nodeId: OPCNodeId(namespace: 0, numericId: 2253))
        description.referenceTypeId = OPCNodeId(namespace: 0, numericId: 31)
        let all = try client.browseAll(description, maxReferences: 0)

        // Pages of two: the server hands out continuation points, BrowseNext
        // collects every page.
        description.requestedMaxReferencesPerNode = 2
        let firstPage = try client.browse(description)
        XCTAssertEqual(firstPage.references.count, 2)
        XCTAssertNotNil(firstPage.continuationPoint, "A small page size yields a continuation point")
        client.releaseContinuationPoint(try XCTUnwrap(firstPage.continuationPoint))

        let paged = try client.browseAll(description, maxReferences: 0)
        XCTAssertFalse(paged.truncated)
        XCTAssertNil(paged.continuationPoint)
        XCTAssertEqual(Set(paged.references.map { $0.nodeId.toString() }),
                       Set(all.references.map { $0.nodeId.toString() }))

        // Stopping early releases the open continuation point: a server keeps
        // only a few per session, so leaking them would make later browses fail.
        for _ in 0..<50 {
            let limited = try client.browseAll(description, maxReferences: 3)
            XCTAssertTrue(limited.truncated)
            XCTAssertEqual(limited.references.count, 3)
        }
        XCTAssertEqual(try client.browseAll(description, maxReferences: 0).references.count, all.references.count)
    }

    // Subscriptions

    func test_createSubscription_returnsRevisedValues() throws {
        let params = OPCSubscriptionParameters.default()
        params.publishingInterval = 1
        let created = try client.createSubscription(params)
        XCTAssertNotEqual(created.subscriptionId, 0)
        XCTAssertEqual(created.requestedPublishingInterval, 1)
        XCTAssertGreaterThan(created.revisedPublishingInterval, 0)
        XCTAssertGreaterThan(created.revisedLifetimeCount, 0)
        XCTAssertTrue(client.subscriptions.contains { $0.subscriptionId == created.subscriptionId })

        let events = try client.createEventMonitor(forNode: OPCNodeId.serverNode(),
                                                   inSubscription: created.subscriptionId, with: nil)
        XCTAssertTrue(events.isGood())
        XCTAssertGreaterThan(events.revisedQueueSize, 0)
        XCTAssertTrue(events.filterIssues.isEmpty)
        XCTAssertNotEqual(events.clientHandle, 0)
    }

    // Lifecycle

    func test_disconnect_alsoStopsTheWorker() {
        client.startAsyncProcessing()
        XCTAssertTrue(client.isProcessing)
        client.disconnect()
        XCTAssertFalse(client.isProcessing)
        XCTAssertNil(client.endpointUrl)
    }

    // Status codes and errors

    func test_statusCodeNames_comeFromTheStack() {
        XCTAssertEqual(OPCStatusCode(code: 0x803A_0000).toString(), "BadNotReadable")
        XCTAssertEqual(OPCStatusCode(code: 0x803B_0000).toString(), "BadNotWritable")
        XCTAssertEqual(OPCStatusCode(code: 0x8036_0000).toString(), "BadIndexRangeInvalid")
        XCTAssertEqual(OPCStatusCode(code: 0x803E_0000).toString(), "BadNotFound")
        XCTAssertTrue(OPCUAStatusCode(code: 0x803A_0000).explained.hasPrefix("BadNotReadable"))
        XCTAssertFalse(OPCStatusCode(code: 0x4000_0000).isGood())
        XCTAssertTrue(OPCStatusCode(code: 0x4000_0000).isUncertain())
        XCTAssertFalse(OPCStatusCode(code: 0x8000_0000).isUncertain(), "Bad is not Uncertain")
    }

    func test_writeError_carriesTheStatusCode() {
        XCTAssertThrowsError(try client.writeValue(OPCVariant(date: Date()), toNode: Self.currentTime)) { error in
            let status = OPCUAStatusCode(error: error)
            XCTAssertNotNil(status, "The UA status travels in userInfo")
            XCTAssertEqual(UInt32(truncatingIfNeeded: (error as NSError).code), status?.code)
            XCTAssertTrue(OPCUAError.describe(error).hasPrefix(status?.name ?? "-"))
        }
    }

    func test_describe_usesLocalizedExplanationOrFallsBack() {
        let withStatus = NSError(domain: OPCUAErrorDomain, code: 0x803B_0000,
                                 userInfo: [OPCUAStatusCodeErrorKey: NSNumber(value: UInt32(0x803B_0000)),
                                            OPCUAErrorDetailKey: "Write failed on device",
                                            NSLocalizedDescriptionKey: "raw"])
        let text = OPCUAError.describe(withStatus)
        XCTAssertTrue(text.hasPrefix("BadNotWritable (0x803B0000): "))
        XCTAssertTrue(text.contains("Write failed on device"))

        let service = NSError(domain: OPCUAErrorDomain, code: 0x803D_0000,
                              userInfo: [OPCUAStatusCodeErrorKey: NSNumber(value: UInt32(0x803D_0000)),
                                         OPCUAErrorDetailKey: "CreateSubscription failed"])
        XCTAssertTrue(OPCUAError.describe(service).hasSuffix(" (CreateSubscription)"),
                      "Only the service name follows the localized explanation")

        let plain = NSError(domain: OPCUABridgeErrorDomain, code: 8,
                            userInfo: [NSLocalizedDescriptionKey: "There is no value to write."])
        XCTAssertEqual(OPCUAError.describe(plain), "There is no value to write.")
        XCTAssertNil(OPCUAStatusCode(error: plain))
    }

    func test_historyReadErrors_nameOnlyTheService() {
        // A German message must not end in an English sentence: the detail
        // after the localized explanation is the bare service name.
        let missing = OPCNodeId(namespace: 1, stringId: "Test.NoSuchNode")
        let end = Date()
        let start = end.addingTimeInterval(-60)
        var messages: [String] = []
        do {
            _ = try client.readHistoryRaw(forNode: missing, startTime: start, endTime: end, maxValues: 10)
        } catch {
            messages.append(OPCUAError.describe(error))
        }
        do {
            _ = try client.readHistoryProcessed(forNode: missing, startTime: start, endTime: end,
                                                processingInterval: 0,
                                                aggregateType: OPCNodeId(namespace: 0, numericId: 2342),
                                                maxValues: 10, cancelToken: nil)
        } catch {
            messages.append(OPCUAError.describe(error))
        }
        XCTAssertEqual(messages.count, 2, "Both reads fail on a node that does not exist")
        XCTAssertTrue(messages.first?.hasSuffix(" (HistoryReadRaw)") ?? false, "\(messages)")
        XCTAssertTrue(messages.last?.hasSuffix(" (HistoryReadProcessed)") ?? false, "\(messages)")
        for message in messages {
            for phrase in [" failed", "aborted", "returned no result"] {
                XCTAssertFalse(message.contains(phrase), message)
            }
        }
    }

    // NodeId parsing (no server needed)

    func test_nodeIdParser_isStrict() throws {
        let semicolon = try OPCNodeId.parse("ns=3;s=\"DB1\".\"a;b\"")
        XCTAssertEqual(semicolon.namespaceIndex, 3)
        XCTAssertEqual(semicolon.identifier as? String, "\"DB1\".\"a;b\"")

        let verbatim = try OPCNodeId.parse("s=x;i=5")
        XCTAssertEqual(verbatim.type, .string, "A later i= fragment must not switch the type")
        XCTAssertEqual(verbatim.identifier as? String, "x;i=5")

        let bytes = try OPCNodeId.parse("ns=2;b=AQID")
        XCTAssertEqual(bytes.identifier as? Data, Data([1, 2, 3]))
        XCTAssertEqual(bytes.toString(), "ns=2;b=AQID")
        XCTAssertEqual(bytes.description, "ns=2;b=AQID")

        for invalid in ["i=abc", "i=4294967296", "ns=70000;i=1", "g=not-a-guid", "b=***", "x=1", "nsu=urn:x;i=1", ""] {
            XCTAssertThrowsError(try OPCNodeId.parse(invalid), invalid)
        }
        XCTAssertTrue(OPCNodeId(string: "i=abc").isNull(), "The lenient initializer falls back to the null NodeId")
    }

    func test_resolveNodeIdString_resolvesNamespaceUris() throws {
        let objects = try client.resolveNodeIdString("nsu=http://opcfoundation.org/UA/;i=85")
        XCTAssertEqual(objects, OPCNodeId.objectsFolder())
        XCTAssertThrowsError(try client.resolveNodeIdString("nsu=urn:unknown:namespace;i=1"))
    }

    // Helpers

    private func addVariable(_ nodeId: OPCNodeId, dataType: UInt32, valueRank: Int32) throws {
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
        descriptor.accessLevel = 3
        try server.addNode(descriptor)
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
