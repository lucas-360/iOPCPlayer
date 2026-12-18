//
//  CoreClientFeatureTests.swift
//  OPC_playerTests
//
//  Core additions against the in-process simulation server on a free port:
//  NumericRange reads and chunked ByteString reads, LocalizedText locales
//  and ExpandedNodeId values that survive a write, the off-main notification
//  counter, reverse-connect cancellation, history cancel tokens, plus
//  model helpers (matrix shape, DateTime markers, connect
//  error text) without a server.
//  Author: Lucas Abdulwahed
//

import Darwin
import Synchronization
import XCTest
@testable import OPC_player

@MainActor
final class CoreClientFeatureTests: XCTestCase {

    private var server: OPCUASimulationServer!
    private var client: OPCUAClient!
    private var port: UInt16 = 0

    private static let bytes = OPCNodeId(namespace: 1, stringId: "Test.Bytes")
    private static let text = OPCNodeId(namespace: 1, stringId: "Test.Text")
    private static let expanded = OPCNodeId(namespace: 1, stringId: "Test.Expanded")
    private static let currentTime = OPCNodeId(namespace: 0, numericId: 2258)

    override func setUp() async throws {
        try await super.setUp()
        server = OPCUASimulationServer()
        try addVariable(Self.bytes, dataType: 15)
        try addVariable(Self.text, dataType: 21)
        try addVariable(Self.expanded, dataType: 18)
        port = try Self.freePort()
        try server.start(onPort: port)
        XCTAssertEqual(server.loadFailureDescriptions, [], "Test nodes must load")
        client = OPCUAClient()
        try client.connect(toEndpoint: "opc.tcp://localhost:\(port)")
    }

    override func tearDown() async throws {
        client?.notificationCountHandler = nil
        client?.disconnect()
        client = nil
        server?.stop()
        server = nil
        try await super.tearDown()
    }

    // NumericRange reads

    func test_indexRangeRead_returnsSliceAndNoDataPastTheEnd() throws {
        let data = Data((0..<3000).map { UInt8($0 % 251) })
        try client.writeValue(OPCVariant(data: data), toNode: Self.bytes)

        let slice = try client.readValue(ofNode: Self.bytes, indexRange: "1000:1999")
        guard case .byteString(let part) = OPCUAVariant(from: slice.value).typedValue else {
            return XCTFail("Expected a ByteString slice")
        }
        XCTAssertEqual(part, data[1000..<2000])

        let pastEnd = try client.readValue(ofNode: Self.bytes, indexRange: "5000:5999")
        XCTAssertEqual(pastEnd.status.code & 0xFFFF_0000, 0x8037_0000, "BadIndexRangeNoData past the end")

        // An empty range reads the whole value.
        let whole = try client.readValue(ofNode: Self.bytes, indexRange: "")
        guard case .byteString(let all) = OPCUAVariant(from: whole.value).typedValue else {
            return XCTFail("Expected the whole ByteString")
        }
        XCTAssertEqual(all, data)
    }

    func test_serviceChunkedRead_reassemblesTheValue() async throws {
        let service = try await connectedService()
        defer { Task { await service.disconnect() } }
        // 3000 bytes: two full slices and a short one; 2048: the end is only
        // noticed by BadIndexRangeNoData.
        for count in [3000, 2048] {
            let data = Data((0..<count).map { UInt8($0 % 253) })
            try client.writeValue(OPCVariant(data: data), toNode: Self.bytes)
            let read = try await service.readByteStringInChunks(of: OPCUANodeId(from: Self.bytes), chunkSize: 1024)
            XCTAssertEqual(read, data, "\(count) bytes")
        }
    }

    // Values that keep their details on a write

    func test_localizedText_keepsLocaleThroughTheModel() throws {
        try client.writeValue(OPCVariant(value: OPCLocalizedText(locale: "de", text: "Hallo"),
                                         builtinType: .localizedText, isArray: false), toNode: Self.text)
        let read = OPCUAVariant(from: try client.readValue(ofNode: Self.text).value)
        XCTAssertEqual(read.locale, "de")

        // Edited text written back keeps the locale.
        var edited = OPCUAVariant(typedValue: .localizedText("Servus"), type: .localizedText)
        edited.locale = read.locale
        try client.writeValue(edited.toObjC(), toNode: Self.text)
        let again = try XCTUnwrap(client.readValue(ofNode: Self.text).value?.value as? OPCLocalizedText)
        XCTAssertEqual(again.locale, "de")
        XCTAssertEqual(again.text, "Servus")
    }

    func test_expandedNodeId_isTypedAndWritable() throws {
        let text = "nsu=urn:example:plant;s=Line1.Speed"
        let variant = OPCUAVariant(typedValue: .nodeId(text), type: .expandedNodeId)
        try client.writeValue(variant.toObjC(), toNode: Self.expanded)

        let read = OPCUAVariant(from: try client.readValue(ofNode: Self.expanded).value)
        XCTAssertEqual(read.builtinType, .expandedNodeId, "No longer opaque")
        guard case .nodeId(let back) = read.typedValue else { return XCTFail("Got \(read.typedValue)") }
        XCTAssertTrue(back.contains("nsu=urn:example:plant"), back)
        XCTAssertTrue(back.contains("s=Line1.Speed"), back)

        // Parsed user input for an ExpandedNodeId variable is accepted.
        let parsed = try OPCUADataTypeRegistry.parseVariant(from: text, dataType: OPCUANodeId(numericId: 18))
        XCTAssertEqual(parsed.builtinType, .expandedNodeId)
        // For a NodeId variable it is still refused (the URI would be lost).
        XCTAssertThrowsError(try OPCUADataTypeRegistry.parseVariant(from: text, dataType: OPCUANodeId(numericId: 17)))
    }

    // Notification counting off the main thread

    func test_notificationCountHandler_countsWithoutDataCallback() async throws {
        let counter = Counter()
        client.notificationCountHandler = { _, count in counter.add(Int(count)) }
        let parameters = OPCSubscriptionParameters.default()
        parameters.publishingInterval = 50
        let subscription = try client.createSubscription(parameters)
        let monitoring = OPCMonitoringParameters.default()
        monitoring.samplingInterval = 50
        _ = try client.createMonitoredItem(forNode: Self.currentTime, inSubscription: subscription.subscriptionId,
                                           with: monitoring)
        client.startAsyncProcessing()
        defer { client.stopAsyncProcessing() }

        let deadline = Date().addingTimeInterval(5)
        while counter.value == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThan(counter.value, 0, "Data changes are counted with no dataChangeCallback set")
    }

    // Model helpers

    func test_shaped_keepsMatrixOnlyWhenTheShapeFits() {
        let six = OPCUAVariant(typedValue: .array((0..<6).map { .double(Double($0)) }), type: .double, isArray: true)
        XCTAssertEqual(six.shaped([2, 3]).arrayDimensions, [2, 3])
        XCTAssertEqual(six.shaped([2, 2]).arrayDimensions, [], "Wrong element count stays flat")
        XCTAssertEqual(six.shaped([6]).arrayDimensions, [], "One dimension is no matrix")
        let scalar = OPCUAVariant(typedValue: .double(1), type: .double)
        XCTAssertEqual(scalar.shaped([1, 1]).arrayDimensions, [])
    }

    func test_dateTimeMarkers_areNamed() {
        XCTAssertEqual(VariantValue.dateTime(OPCUADateTime.minDate).description, "(null)")
        XCTAssertEqual(VariantValue.dateTime(OPCUADateTime.maxDate).description, "MaxDateTime")
        XCTAssertNotEqual(VariantValue.dateTime(Date(timeIntervalSince1970: 0)).description, "(null)")
    }

    func test_connectFailureMessage_appendsTheLastDiagnosticLines() {
        let message = OPCUAService.connectFailureMessage(
            "BadSecurityChecksFailed",
            diagnostics: "line 1\nline 2\nBadSecurityChecksFailed\nline 3\nline 4",
            maxLines: 2)
        XCTAssertEqual(message, "BadSecurityChecksFailed\nline 3\nline 4")
        XCTAssertEqual(OPCUAService.connectFailureMessage("Bad", diagnostics: "  \n"), "Bad")
    }

    // Helpers

    private func connectedService() async throws -> OPCUAService {
        let service = TestEnvironment.service()
        service.persistToDatabase = false
        var config = OPCUAClientConfiguration()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        try await service.connect(to: "opc.tcp://localhost:\(port)", configuration: config)
        return service
    }

    // Reverse connect cancellation (no reverse server needed)

    func test_reverseConnect_cancelBeforeStart_endsTheWaitAtOnce() throws {
        let reverse = OPCUAClient()
        let listenPort = try Self.freePort()
        // The service may cancel before its queue runs the handshake.
        reverse.cancelReverseConnect()
        let started = ContinuousClock.now
        XCTAssertThrowsError(try reverse.connectReverse(onPort: listenPort, listenHosts: ["127.0.0.1"],
                                                        timeout: 20_000, expectedServerUri: nil)) { error in
            XCTAssertEqual(OPCUAStatusCode(error: error)?.code, 0x802C_0000, "BadRequestCancelledByClient")
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), "Not the 20 s timeout")
        reverse.disconnect()
    }

    func test_reverseConnect_userNameOverNone_isRefusedEvenWithExpectedServer() throws {
        let config = OPCClientConfig.default()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        config.authType = .userName
        config.username = "operator"
        config.password = "secret"
        let reverse = OPCUAClient(config: config)
        let listenPort = try Self.freePort()
        let started = ContinuousClock.now
        // Over None the expected URI is only the peer's own claim.
        XCTAssertThrowsError(try reverse.connectReverse(onPort: listenPort, listenHosts: ["127.0.0.1"],
                                                        timeout: 20_000, expectedServerUri: "urn:plant:plc")) { error in
            XCTAssertEqual(OPCUAStatusCode(error: error)?.code, 0x80E6_0000, "BadSecurityModeInsufficient")
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), "Refused before listening")
        reverse.disconnect()
    }

    func test_reverseConnect_afterIdleDisconnect_isNotCancelled() throws {
        let reverse = OPCUAClient()
        let listenPort = try Self.freePort()
        // A disconnect without a running wait leaves no cancel behind.
        reverse.disconnect()
        XCTAssertThrowsError(try reverse.connectReverse(onPort: listenPort, listenHosts: ["127.0.0.1"],
                                                        timeout: 400, expectedServerUri: nil)) { error in
            XCTAssertEqual(OPCUAStatusCode(error: error)?.code, 0x800A_0000, "BadTimeout, not cancelled")
        }
        reverse.disconnect()
    }

    func test_historyCancelToken_isPerRead() {
        let first = OPCHistoryCancelToken()
        let second = OPCHistoryCancelToken()
        first.cancel()
        XCTAssertTrue(first.isCancelled)
        XCTAssertFalse(second.isCancelled)
    }

    private final class Counter: Sendable {
        private let total = Mutex(0)
        func add(_ count: Int) { total.withLock { $0 += count } }
        var value: Int { total.withLock { $0 } }
    }

    private func addVariable(_ nodeId: OPCNodeId, dataType: UInt32) throws {
        let descriptor = OPCServerNodeDescriptor()
        descriptor.nodeId = nodeId
        descriptor.browseName = nodeId.identifier as? String ?? "Variable"
        descriptor.displayName = descriptor.browseName
        descriptor.nodeClass = .variable
        descriptor.parentNodeId = OPCNodeId.objectsFolder()
        descriptor.referenceToParent = OPCNodeId(namespace: 0, numericId: 35)
        descriptor.typeDefinition = OPCNodeId(namespace: 0, numericId: 63)
        descriptor.dataType = OPCNodeId(namespace: 0, numericId: dataType)
        descriptor.valueRank = -1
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
