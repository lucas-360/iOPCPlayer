//
//  OPCUAClientCoreTests.swift
//  OPC_playerTests
//
//  The C++ client against the in-process simulation server on a free port:
//  rejected monitored items (context ownership), browse errors, timestamp
//  precision, server info, per-batch delivery, fast disconnect, the
//  reconnect into a new session after a server restart and the atomic
//  replacement of the instance certificate.
//  Author: Lucas Abdulwahed
//

import Darwin
import XCTest
@testable import OPC_player

@MainActor
final class OPCUAClientCoreTests: XCTestCase {

    private var server: OPCUASimulationServer!
    private var client: OPCUAClient!
    private var port: UInt16 = 0

    override func setUp() async throws {
        try await super.setUp()
        server = OPCUASimulationServer()
        port = try Self.freePort()
        try server.start(onPort: port)
        client = OPCUAClient()
        try client.connect(toEndpoint: "opc.tcp://localhost:\(port)")
    }

    override func tearDown() async throws {
        client?.connectionStateCallback = nil
        client?.sessionEventCallback = nil
        client?.subscriptionStatusCallback = nil
        client?.dataChangeCallback = nil
        client?.stopAsyncProcessing()
        client?.disconnect()
        client = nil
        server?.stop()
        server = nil
        try await super.tearDown()
    }

    // Monitored items

    func test_rejectedMonitoredItems_doNotCrashAndValidOnesStillWork() throws {
        let subscriptionId = try createSubscription()
        let unknown = OPCNodeId(namespace: 0, numericId: 999_999)
        // open62541 releases the item context of every rejected create itself;
        // a second release (the old double free) corrupts the heap here.
        for _ in 0..<25 {
            let result = try? client.createMonitoredItem(forNode: unknown, inSubscription: subscriptionId,
                                                         with: nil)
            if let result {
                XCTAssertTrue(result.status.isBad(), "Unknown node must be rejected")
            }
        }
        // An Object node has no Value attribute.
        let server = OPCNodeId(namespace: 0, numericId: 2253)
        let objectResult = try? client.createMonitoredItem(forNode: server, inSubscription: subscriptionId,
                                                           with: nil)
        XCTAssertTrue(objectResult?.status.isBad() ?? true)

        let currentTime = OPCNodeId(namespace: 0, numericId: 2258)
        let valid = try client.createMonitoredItem(forNode: currentTime, inSubscription: subscriptionId,
                                                   with: nil)
        XCTAssertTrue(valid.status.isGood())
        XCTAssertNoThrow(try client.deleteMonitoredItem(valid.monitoredItemId, fromSubscription: subscriptionId))
        XCTAssertNoThrow(try client.deleteSubscription(subscriptionId))
    }

    func test_rejectedEventMonitor_doesNotCrash() throws {
        let subscriptionId = try createSubscription()
        // A variable is no event notifier: the server rejects the item.
        let variable = OPCNodeId(namespace: 0, numericId: 2258)
        for _ in 0..<10 {
            let result = try? client.createEventMonitor(forNode: variable, inSubscription: subscriptionId,
                                                        with: nil)
            if let result {
                XCTAssertFalse(result.status.isGood())
            }
        }
        let serverObject = OPCNodeId(namespace: 0, numericId: 2253)
        let events = try client.createEventMonitor(forNode: serverObject, inSubscription: subscriptionId,
                                                   with: nil)
        XCTAssertTrue(events.status.isGood())
    }

    func test_dataChanges_areDeliveredPerPublishBatch() async throws {
        let subscriptionId = try createSubscription(publishingInterval: 200)
        var largestBatch = 0
        let received = expectation(description: "batch with several notifications")
        received.assertForOverFulfill = false
        client.dataChangeCallback = { _, notifications in
            largestBatch = max(largestBatch, notifications.count)
            if notifications.count > 1 { received.fulfill() }
        }
        let params = OPCMonitoringParameters.default()
        params.samplingInterval = 50
        for _ in 0..<10 {
            params.clientHandle = 0
            let result = try client.createMonitoredItem(forNode: OPCNodeId(namespace: 0, numericId: 2258),
                                                        inSubscription: subscriptionId, with: params)
            XCTAssertTrue(result.status.isGood())
        }
        client.startAsyncProcessing()
        await fulfillment(of: [received], timeout: 10)
        XCTAssertGreaterThan(largestBatch, 1, "One publish response must reach Swift as one batch")
    }

    // Browse

    func test_browseOfUnknownNode_isAnErrorNotAnEmptyFolder() {
        let description = OPCBrowseDescription(nodeId: OPCNodeId(namespace: 0, numericId: 999_999))
        description.referenceTypeId = OPCNodeId(namespace: 0, numericId: 33)
        description.includeSubtypes = true
        XCTAssertThrowsError(try client.browse(description)) { error in
            XCTAssertEqual(UInt32(truncatingIfNeeded: (error as NSError).code), 0x8034_0000,
                           "BadNodeIdUnknown must surface")
        }
        XCTAssertThrowsError(try client.browseChildren(of: OPCNodeId(namespace: 0, numericId: 999_999)))
    }

    func test_browseChildren_ofServerObject_returnsReferences() throws {
        let children = try client.browseChildren(of: OPCNodeId(namespace: 0, numericId: 2253))
        XCTAssertFalse(children.isEmpty)
    }

    // Read

    func test_readValue_keepsServerTimestampsWithSubSecondPrecision() throws {
        let currentTime = OPCNodeId(namespace: 0, numericId: 2258)
        var sawFraction = false
        for _ in 0..<5 {
            let value = try client.readValue(ofNode: currentTime)
            XCTAssertTrue(value.isGood())
            let server = try XCTUnwrap(value.serverTimestamp, "ServerTimestamp comes from the server")
            // Never the local clock substitute of the old readValue: the
            // server stamps it, so it is close to but not after "now".
            XCTAssertLessThan(abs(server.timeIntervalSinceNow), 30)
            let fraction = server.timeIntervalSince1970.truncatingRemainder(dividingBy: 1)
            if fraction > 0.000_5 { sawFraction = true }
            Thread.sleep(forTimeInterval: 0.013)
        }
        XCTAssertTrue(sawFraction, "Timestamps must not be cut to whole seconds")
    }

    // Server info

    func test_serverInfo_isFilledFromTheLiveConnection() throws {
        let info = try client.getServerInfo()
        XCTAssertFalse(info.application.applicationName.text.isEmpty)
        XCTAssertFalse(info.application.applicationUri.isEmpty)
        XCTAssertTrue(info.namespaceArray.contains("http://opcfoundation.org/UA/"))
        XCTAssertFalse(info.endpoints.isEmpty)
    }

    // Lifecycle

    func test_disconnectWithSubscriptions_isQuick() throws {
        for _ in 0..<5 { _ = try createSubscription() }
        client.startAsyncProcessing()
        let start = Date()
        client.stopAsyncProcessing()
        client.disconnect()
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertFalse(client.isConnected)
    }

    func test_startAsyncProcessingTwice_isHarmless() {
        client.startAsyncProcessing()
        client.startAsyncProcessing()
        XCTAssertTrue(client.isProcessing)
        client.stopAsyncProcessing()
        XCTAssertFalse(client.isProcessing)
    }

    func test_channelDrop_resumesTheSessionAndKeepsSubscriptions() async throws {
        let subscriptionId = try createSubscription()
        let messages = try await dropAndAwaitReconnect(replacingServer: false)
        // The server kept the session across its restart: re-activating it
        // keeps every subscription, so Swift must not re-create them.
        XCTAssertTrue(messages.contains("Session resumed"), "Resume expected, got \(messages)")
        XCTAssertEqual(client.subscriptionIds.map(\.uint32Value), [subscriptionId])
        let item = try client.createMonitoredItem(forNode: OPCNodeId(namespace: 0, numericId: 2258),
                                                  inSubscription: subscriptionId, with: nil)
        XCTAssertTrue(item.status.isGood(), "The resumed subscription is still alive on the server")
    }

    func test_sessionEvents_reportTheDropAndTheResume() async throws {
        var kinds: [OPCSessionEventKind] = []
        client.sessionEventCallback = { event in kinds.append(event.kind) }
        _ = try createSubscription()
        _ = try await dropAndAwaitReconnect(replacingServer: false)
        // Delivered on the main queue in C++ order, before or with the state message.
        for _ in 0..<20 where !kinds.contains(.resumed) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(kinds.contains(.lost), "Lost expected, got \(kinds.map(\.rawValue))")
        XCTAssertTrue(kinds.contains(.resumed), "Resumed expected, got \(kinds.map(\.rawValue))")
        if let lost = kinds.firstIndex(of: .lost), let resumed = kinds.firstIndex(of: .resumed) {
            XCTAssertLessThan(lost, resumed)
        }
        client.sessionEventCallback = nil
    }

    func test_newServerInstance_reconnectsIntoNewSessionWithoutStaleSubscriptions() async throws {
        _ = try createSubscription()
        let messages = try await dropAndAwaitReconnect(replacingServer: true)
        // A new server process has no sessions: the client comes back with a
        // new one and forgets the old subscription ids in the same step.
        XCTAssertTrue(messages.contains("Session activated"), "New session expected, got \(messages)")
        XCTAssertTrue(client.subscriptionIds.isEmpty, "Stale subscriptions must be forgotten")
        XCTAssertNoThrow(try client.readValue(ofNode: OPCNodeId(namespace: 0, numericId: 2258)))
        XCTAssertNoThrow(try createSubscription(), "Subscriptions can be created on the new session")
    }

    func test_expiredSubscription_isReportedLost() async throws {
        // Shortest lifetime the server grants (3 × 100 ms). Without the worker
        // no Publish requests go out, so the server lets it expire.
        let params = OPCSubscriptionParameters.default()
        params.publishingInterval = 100
        params.maxKeepAliveCount = 1
        params.lifetimeCount = 3
        let subscriptionId = try client.createSubscription(params).subscriptionId
        try await Task.sleep(for: .milliseconds(1500))

        var lost: [OPCSubscriptionStatusEvent] = []
        client.subscriptionStatusCallback = { event in
            if event.lost { lost.append(event) }
        }
        let start = ContinuousClock.now
        client.startAsyncProcessing()
        for _ in 0..<300 where lost.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        let elapsed = ContinuousClock.now - start
        client.subscriptionStatusCallback = nil
        XCTAssertEqual(lost.map(\.subscriptionId), [subscriptionId], "The expired subscription must be reported lost")
        // The server answers every publish with BadNoSubscription: noticed at
        // once, not after the client library's inactivity timeout (about 11 s).
        XCTAssertLessThan(elapsed, .seconds(5), "Reported after \(elapsed)")
        XCTAssertTrue(client.isConnected, "Losing a subscription is no session loss")
        XCTAssertFalse(client.subscriptionIds.map(\.uint32Value).contains(subscriptionId))
    }

    func test_logFloodGuard_capsOneFormatAndCountsTheDroppedLines() async throws {
        // Every discovery attempt at a closed port logs the same dozen lines;
        // many attempts within a second are a flood of each of these formats.
        let closedPort = try Self.freePort()
        let url = "opc.tcp://127.0.0.1:\(closedPort)"
        let failure = "Could not open a TCP connection to the Endpoint at \(url)"
        // Earlier discovery (another test, a repeated run) may still hold an
        // open second whose count names its own sample line: let it run out,
        // then one attempt flushes it and starts this test's seconds.
        try await Task.sleep(for: .milliseconds(1100))
        _ = try? OPCUAClient.getEndpointsForUrl(url)
        let mark = OPCUAClient.discoveryLog(afterSequence: 0).last?.sequence ?? 0
        // More than twice the per-second limit, so a flood that straddles two
        // one-second windows still drops lines of every format.
        let attempts = 60
        let started = ContinuousClock.now
        for _ in 0..<attempts {
            _ = try? OPCUAClient.getEndpointsForUrl(url)
        }
        let floodSeconds = Int((ContinuousClock.now - started).components.seconds) + 1
        try await Task.sleep(for: .milliseconds(1200))
        // The next line after the second names the count of the dropped ones.
        _ = try? OPCUAClient.getEndpointsForUrl(url)
        let entries = OPCUAClient.discoveryLog(afterSequence: mark)
        let lines = entries.map(\.message)

        let admitted = lines.count { $0 == failure }
        let summaryPrefix = " more lines like \"\(failure)\" were not logged"
        let dropped = lines.compactMap { line -> Int? in
            guard line.hasSuffix(summaryPrefix) else { return nil }
            return Int(line.dropLast(summaryPrefix.count))
        }
        XCTAssertLessThanOrEqual(admitted, 20 * floodSeconds + 1, "At most 20 lines of one format per second")
        // The discovery log keeps the last 500 lines. On a busy machine the
        // flood spreads over more windows, more lines get through and the
        // oldest ones after the mark are gone; then the per-line bookkeeping
        // below cannot be checked, only the limit above.
        let evicted = entries.first.map { $0.sequence != mark + 1 } ?? true
        if evicted || floodSeconds > 2 {
            throw XCTSkip("Flood took \(floodSeconds) s or outgrew the discovery log; only the rate limit was checked")
        }
        XCTAssertFalse(dropped.isEmpty, "The dropped lines are counted")
        XCTAssertTrue(dropped.allSatisfy { $0 > 0 })
        XCTAssertEqual(admitted + dropped.reduce(0, +), attempts + 1, "Every line is either logged or counted")
        // The other formats of each attempt still get through.
        XCTAssertTrue(lines.contains("Starting the EventLoop"), "\(lines.suffix(20))")
        XCTAssertGreaterThan(Set(lines).count, 5)
    }

    func test_logFloodGuard_countNamesALineOfItsOwnSecond() async throws {
        // Two floods of the same format at different endpoints: the count of
        // the second one must show the second endpoint, not the first.
        let first = "opc.tcp://127.0.0.1:\(try Self.freePort())"
        let second = "opc.tcp://127.0.0.1:\(try Self.freePort())"
        let prefix = "Could not open a TCP connection to the Endpoint at "
        // A second opened by earlier discovery runs out first.
        try await Task.sleep(for: .milliseconds(1100))
        for _ in 0..<30 { _ = try? OPCUAClient.getEndpointsForUrl(first) }
        try await Task.sleep(for: .milliseconds(1100))
        let mark = OPCUAClient.discoveryLog(afterSequence: 0).last?.sequence ?? 0
        let started = ContinuousClock.now
        for _ in 0..<30 { _ = try? OPCUAClient.getEndpointsForUrl(second) }
        if ContinuousClock.now - started > .milliseconds(900) {
            throw XCTSkip("The second flood did not fit into one second")
        }
        try await Task.sleep(for: .milliseconds(1100))
        _ = try? OPCUAClient.getEndpointsForUrl(second)
        let counts = OPCUAClient.discoveryLog(afterSequence: mark).map(\.message)
            .filter { $0.contains(" more lines like \"\(prefix)") }
        XCTAssertEqual(counts.count, 2, "One count per flood: \(counts)")
        XCTAssertTrue(counts.first?.hasSuffix("\(prefix)\(first)\" were not logged") ?? false, "\(counts)")
        XCTAssertTrue(counts.last?.hasSuffix("\(prefix)\(second)\" were not logged") ?? false, "\(counts)")
    }

    func test_serviceCalls_failFastWhileTheServerIsDown() async throws {
        client.startAsyncProcessing()
        server.stop()
        // Wait until the client noticed the drop.
        for _ in 0..<100 where client.isConnected {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(client.isConnected)
        let start = Date()
        XCTAssertThrowsError(try client.readValue(ofNode: OPCNodeId(namespace: 0, numericId: 2258)))
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5, "No waiting for a reconnect attempt")
        let stopStart = Date()
        client.stopAsyncProcessing()
        client.disconnect()
        XCTAssertLessThan(Date().timeIntervalSince(stopStart), 2, "Disconnect must not wait out a connect attempt")
    }

    func test_serverInfoDuringOutage_doesNotBreakTheResume() async throws {
        let subscriptionId = try createSubscription()
        var messages: [String] = []
        let back = expectation(description: "session re-activated")
        back.assertForOverFulfill = false
        client.connectionStateCallback = { connected, message in
            messages.append(message)
            if connected { back.fulfill() }
        }
        server.stop()
        try await Task.sleep(for: .milliseconds(300))
        // The Read inside loses the channel. GetEndpoints must not fall back to
        // its own connect (which closes the session and leaves open62541 in
        // "no session" mode, so the reconnect would never activate one).
        _ = try? client.getServerInfo()
        try server.start(onPort: port)
        client.startAsyncProcessing()

        await fulfillment(of: [back], timeout: 30)
        XCTAssertTrue(messages.contains("Session resumed"), "Resume expected, got \(messages)")
        XCTAssertEqual(client.subscriptionIds.map(\.uint32Value), [subscriptionId])
    }

    // Certificate

    func test_certificateRegeneration_replacesBothFilesOrNeither() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OPCUAClientCoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let certPath = directory.appendingPathComponent("client.der").path
        let keyPath = directory.appendingPathComponent("client.key").path

        try OPCUAClient.generateInstanceCertificate(toCertPath: certPath, keyPath: keyPath,
                                                    applicationUri: "urn:test:client", commonName: "Test")
        let certificate = try Data(contentsOf: URL(fileURLWithPath: certPath))
        XCTAssertFalse(certificate.isEmpty)
        let keyMode = try FileManager.default.attributesOfItem(atPath: keyPath)[.posixPermissions] as? NSNumber
        XCTAssertEqual(keyMode?.intValue, 0o600, "The private key is readable by the owner only")

        // The key cannot be written (its path is a directory): the old
        // certificate must stay, never paired with a key it does not belong to.
        let blockedKeyPath = directory.appendingPathComponent("blocked.key")
        try FileManager.default.createDirectory(at: blockedKeyPath.appendingPathComponent("inner"),
                                                withIntermediateDirectories: true)
        XCTAssertThrowsError(try OPCUAClient.generateInstanceCertificate(
            toCertPath: certPath, keyPath: blockedKeyPath.path,
            applicationUri: "urn:test:client", commonName: "Test"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: certPath)), certificate,
                       "A failed regeneration keeps the old certificate")

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.contains(".tmp-") || $0.contains(".bak-") }
        XCTAssertTrue(leftovers.isEmpty, "No temp files left behind: \(leftovers)")
    }

    // Helpers

    /// Stop the server (optionally replace it by a fresh instance on the same
    /// port), restart it and wait until the client reports the session again.
    private func dropAndAwaitReconnect(replacingServer: Bool) async throws -> [String] {
        var messages: [String] = []
        let back = expectation(description: "session re-activated")
        back.assertForOverFulfill = false
        client.connectionStateCallback = { connected, message in
            messages.append(message)
            if connected { back.fulfill() }
        }
        client.startAsyncProcessing()

        server.stop()
        try await Task.sleep(for: .milliseconds(500))
        if replacingServer {
            server = OPCUASimulationServer()
        }
        try server.start(onPort: port)

        await fulfillment(of: [back], timeout: 30)
        XCTAssertTrue(client.isConnected)
        XCTAssertTrue(messages.contains("Session closed"), "Drop expected, got \(messages)")
        return messages
    }

    private func createSubscription(publishingInterval: Double = 500) throws -> UInt32 {
        let params = OPCSubscriptionParameters.default()
        params.publishingInterval = publishingInterval
        let id = try client.createSubscription(params).subscriptionId
        XCTAssertNotEqual(id, 0)
        return id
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
