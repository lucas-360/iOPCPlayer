//
//  OPCUAServiceTests.swift
//  OPC_playerTests
//
//  OPCUAService without a server: the state a new service starts with, the
//  endpoint URL validation (exact message per rule), and that every
//  operation without a session fails with the matching error instead of a
//  crash or an empty result. Live-server behaviour is covered by the
//  integration suites (CoreAPITests, OPCUAClientCoreTests, …).
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class OPCUAServiceTests: XCTestCase {

    // Initial state

    func test_newService_isDisconnectedAndEmpty() {
        let service = TestEnvironment.service()
        XCTAssertEqual(service.connectionState, .disconnected)
        XCTAssertFalse(service.isConnected)
        XCTAssertFalse(service.hasClient)
        XCTAssertNil(service.serverInfo)
        XCTAssertNil(service.endpointUrl)
        XCTAssertTrue(service.subscriptions.isEmpty)
        XCTAssertTrue(service.recentDataChanges.isEmpty)
        XCTAssertTrue(service.recentEvents.isEmpty)
        XCTAssertFalse(service.isReadOnly)
        XCTAssertFalse(service.persistToDatabase, "Test settings start without recording")
    }

    func test_recordingChoice_startsFromTheInjectedSettings() {
        XCTAssertTrue(TestEnvironment.service(isolatedDefaults(recording: true)).persistToDatabase)
        XCTAssertFalse(TestEnvironment.service(isolatedDefaults(recording: false)).persistToDatabase)
    }

    func test_logOnlyMarkedNodes_isKeptInTheInjectedSettings() {
        let defaults = isolatedDefaults()
        let service = TestEnvironment.service(defaults)
        XCTAssertFalse(service.logOnlyMarkedNodes)
        service.logOnlyMarkedNodes = true
        XCTAssertTrue(defaults.bool(forKey: "logOnlyMarkedNodes"))
        XCTAssertTrue(TestEnvironment.service(defaults).logOnlyMarkedNodes)
        XCTAssertFalse(TestEnvironment.service(isolatedDefaults()).logOnlyMarkedNodes)
    }

    // URL validation

    private func assertConnectRejected(_ url: String, _ expected: String,
                                       file: StaticString = #filePath, line: UInt = #line) async {
        let service = TestEnvironment.service()
        do {
            try await service.connect(to: url)
            XCTFail("'\(url)' must be rejected", file: file, line: line)
        } catch OPCUAError.connectionFailed(let message) {
            XCTAssertEqual(message, expected, file: file, line: line)
        } catch {
            XCTFail("Expected connectionFailed for '\(url)', got \(error)", file: file, line: line)
        }
        XCTAssertEqual(service.connectionState, .disconnected, "A rejected URL never starts connecting",
                       file: file, line: line)
    }

    func test_connect_rejectsInvalidURLsWithTheirReason() async {
        await assertConnectRejected("", String(localized: "Server URL cannot be empty"))
        await assertConnectRejected("http://localhost:4840",
                                    String(localized: "Invalid URL scheme. Use 'opc.tcp://' or 'opc.https://'"))
        await assertConnectRejected("opc.tcp://:4840", String(localized: "URL must contain a valid hostname"))
        await assertConnectRejected("opc.tcp://localhost;rm -rf /", String(localized: "Malformed URL format"))
        await assertConnectRejected("opc.tcp://localhost:4840/it's", String(localized: "URL contains invalid characters"))
    }

    func test_validateEndpointUrl_acceptsBothSchemesAndIPv6() {
        XCTAssertNoThrow(try OPCUAService.validateEndpointUrl("opc.tcp://plc:4840"))
        XCTAssertNoThrow(try OPCUAService.validateEndpointUrl("OPC.TCP://plc"))
        XCTAssertNoThrow(try OPCUAService.validateEndpointUrl("opc.https://plc:443/ua"))
        XCTAssertNoThrow(try OPCUAService.validateEndpointUrl("opc.tcp://[fe80::1]:4840"))
    }

    // Operations without a session

    /// Runs `body` and expects exactly `OPCUAError.notConnected`.
    private func assertNotConnected(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                                    _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("\(what) must fail without a session", file: file, line: line)
        } catch OPCUAError.notConnected {
            // expected
        } catch {
            XCTFail("\(what): expected notConnected, got \(error)", file: file, line: line)
        }
    }

    func test_operationsWithoutSession_failWithNotConnected() async {
        let service = TestEnvironment.service()
        let node = OPCUANodeId(numericId: 2258)
        await assertNotConnected("browseChildren") { _ = try await service.browseChildren(of: .objects) }
        await assertNotConnected("readValue") { _ = try await service.readValue(of: node) }
        await assertNotConnected("readValues") { _ = try await service.readValues(of: [node]) }
        await assertNotConnected("readNodeInfo") { _ = try await service.readNodeInfo(of: node) }
        await assertNotConnected("writeValue") {
            try await service.writeValue(OPCUAVariant(value: Int32(1), type: .int32), to: node)
        }
    }

    func test_createSubscriptionWithoutSession_failsAndCreatesNothing() async {
        let service = TestEnvironment.service()
        do {
            _ = try await service.createSubscription(publishingInterval: 500)
            XCTFail("Must fail without a session")
        } catch OPCUAError.subscriptionFailed, OPCUAError.notConnected {
            // expected
        } catch {
            XCTFail("Expected a subscription error, got \(error)")
        }
        XCTAssertTrue(service.subscriptions.isEmpty)
    }

    func test_readOnly_isCheckedBeforeTheSession() async {
        let service = TestEnvironment.service()
        service.isReadOnly = true
        do {
            try await service.writeValue(OPCUAVariant(value: Int32(1), type: .int32), to: OPCUANodeId(numericId: 2258))
            XCTFail("Must be refused")
        } catch OPCUAError.readOnly {
            // expected: refused before anything is sent
        } catch {
            XCTFail("Expected readOnly, got \(error)")
        }
    }

    func test_disconnectWithoutSession_isHarmless() async {
        let service = TestEnvironment.service()
        await service.disconnect()
        await service.disconnect()
        XCTAssertEqual(service.connectionState, .disconnected)
        XCTAssertFalse(service.hasClient)
    }

    // Static discovery

    func test_discoverEndpoints_rejectsInvalidURLs() async {
        for (url, message) in [("", String(localized: "Discovery URL cannot be empty")),
                               ("ftp://localhost:4840", String(localized: "Invalid URL scheme for discovery"))] {
            do {
                _ = try await OPCUAService.discoverEndpoints(at: url)
                XCTFail("'\(url)' must be rejected")
            } catch OPCUAError.discoveryFailed(let reason) {
                XCTAssertEqual(reason, message)
            } catch {
                XCTFail("Expected discoveryFailed for '\(url)', got \(error)")
            }
        }
    }
}
