//
//  ShellLogicTests.swift
//  OPC_playerTests
//
//  Smaller rules of the app shell: what a disconnect would lose, settings
//  ranges, typed input validation, server status parsing, help topics.
//  Author: Lucas Abdulwahed
//

import XCTest
import SwiftUI
@testable import OPC_player

@MainActor
final class ShellLogicTests: XCTestCase {

    // Disconnect confirmation

    func test_lossSummary_nilWhenNothingIsLost() {
        XCTAssertNil(ConnectionActions.lossSummary(subscriptions: 0, monitoredItems: 0, eventMonitor: false, recording: false))
    }

    func test_lossSummary_namesItemsMonitorAndRecording() throws {
        let text = try XCTUnwrap(ConnectionActions.lossSummary(subscriptions: 2, monitoredItems: 312,
                                                                eventMonitor: true, recording: true))
        XCTAssertTrue(text.contains("312"))
        XCTAssertTrue(text.contains(String(localized: "the event monitor")))
        XCTAssertTrue(text.contains(String(localized: "the history recording")))
    }

    func test_lossSummary_forAnUnconnectedViewModel_isNil() {
        XCTAssertNil(ConnectionActions.lossSummary(for: TestEnvironment.mainViewModel()))
    }

    // Settings

    func test_settingsLimits_matchTheConsumers() {
        XCTAssertNil(SettingsLimits.violation(5000, in: SettingsLimits.connectTimeout, unit: "ms"))
        XCTAssertNotNil(SettingsLimits.violation(0, in: SettingsLimits.connectTimeout, unit: "ms"))
        XCTAssertNotNil(SettingsLimits.violation(-5, in: SettingsLimits.publishingInterval, unit: "ms"))
        XCTAssertNotNil(SettingsLimits.violation(.nan, in: SettingsLimits.publishingInterval, unit: "ms"))
        XCTAssertEqual(SettingsLimits.clamped(20, to: SettingsLimits.publishingInterval), 50)
        XCTAssertEqual(SettingsLimits.clamped(.infinity, to: SettingsLimits.publishingInterval), 50)
        // Same bounds as MainViewModel.defaultConfiguration / AppSettings.
        XCTAssertEqual(MainViewModel.clampedTimeout(0, 1_000...120_000), UInt32(SettingsLimits.connectTimeout.lowerBound))
        XCTAssertEqual(SettingsLimits.publishingInterval.upperBound, 10_000)
    }

    // Typed input (no character filtering; validation instead)

    func test_inputType_mapsByteTypes() {
        XCTAssertEqual(OPCUAInputType.from(dataTypeString: "SByte"), .sbyte)
        XCTAssertEqual(OPCUAInputType.from(dataTypeString: "i=3"), .byte)
        XCTAssertEqual(OPCUAInputType.from(dataTypeString: "byte"), .byte)
        XCTAssertEqual(OPCUAInputType.byte.stepperRange, 0...255)
        XCTAssertNil(OPCUAInputType.uint64.stepperRange)
    }

    func test_inputValidation_acceptsHexExponentsAndLists() {
        XCTAssertNil(OPCUAInputType.int32.validationMessage(for: "0x1F"))
        XCTAssertNil(OPCUAInputType.double.validationMessage(for: "1e-3"))
        XCTAssertNil(OPCUAInputType.int16.validationMessage(for: "1; 2; 3"), "Array input is not rejected")
        XCTAssertNil(OPCUAInputType.int32.validationMessage(for: ""))
    }

    func test_inputValidation_reportsOutOfRangeAndGarbage() {
        XCTAssertNotNil(OPCUAInputType.byte.validationMessage(for: "300"))
        XCTAssertNotNil(OPCUAInputType.sbyte.validationMessage(for: "-129"))
        XCTAssertNotNil(OPCUAInputType.int32.validationMessage(for: "12abc"))
        XCTAssertNil(OPCUAInputType.string.validationMessage(for: "anything"))
    }

    // Server status

    func test_serverStatusSnapshot_parsesStateServiceLevelAndShutdown() {
        let id = ServerStatusSnapshot.ID.self
        let snapshot = ServerStatusSnapshot(values: [
            id.state: .enumeration(EnumerationValue(value: 4, name: "Shutdown")),
            id.serviceLevel: .byte(150),
            id.secondsTillShutdown: .uint32(30),
            id.shutdownReason: .localizedText("Maintenance"),
            id.productName: .string("Test Server"),
            id.diagnosticsEnabled: .boolean(false),
            id.redundancySupport: .int32(3),
        ])
        XCTAssertEqual(snapshot.state, 4)
        XCTAssertEqual(snapshot.stateName, String(localized: "Shutdown"))
        XCTAssertTrue(snapshot.isShuttingDown)
        XCTAssertEqual(snapshot.serviceLevel, 150)
        XCTAssertEqual(snapshot.serviceLevelColor, .orange)
        XCTAssertEqual(snapshot.text(id.shutdownReason), "Maintenance")
        XCTAssertEqual(snapshot.text(id.productName), "Test Server")
        XCTAssertEqual(snapshot.diagnosticsEnabled, false)
        XCTAssertEqual(snapshot.redundancyName, "Hot")
        XCTAssertNil(snapshot.text(id.buildNumber))
    }

    func test_serverStatusSnapshot_runningServerIsNotShuttingDown() {
        let snapshot = ServerStatusSnapshot(values: [ServerStatusSnapshot.ID.state: .int32(0),
                                                     ServerStatusSnapshot.ID.secondsTillShutdown: .uint32(0)])
        XCTAssertFalse(snapshot.isShuttingDown)
        XCTAssertEqual(snapshot.stateName, String(localized: "Running"))
    }

    func test_serverStatusSnapshot_malformedNumbersDoNotTrap() {
        let id = ServerStatusSnapshot.ID.self
        let counter = id.diagnostics[0].id
        let snapshot = ServerStatusSnapshot(values: [
            id.state: .double(.nan),
            id.serviceLevel: .double(.infinity),
            id.secondsTillShutdown: .double(-.infinity),
            id.redundancySupport: .double(1e30),
            counter: .uint64(.max),
        ])
        XCTAssertNil(snapshot.state)
        XCTAssertNil(snapshot.stateName)
        XCTAssertNil(snapshot.serviceLevel)
        XCTAssertEqual(snapshot.serviceLevelColor, .secondary)
        XCTAssertNil(snapshot.secondsTillShutdown)
        XCTAssertFalse(snapshot.isShuttingDown)
        XCTAssertNil(snapshot.redundancyName)
        XCTAssertNil(snapshot.int(counter), "UInt64.max does not fit Int")

        let fractional = ServerStatusSnapshot(values: [id.serviceLevel: .double(200.7), counter: .uint64(42)])
        XCTAssertEqual(fractional.serviceLevel, 200)
        XCTAssertEqual(fractional.int(counter), 42)
    }

    // Help

    func test_helpTopics_haveStableIdsAcrossLanguages() {
        let german = HelpContent.topics(for: .de).map(\.id)
        let english = HelpContent.topics(for: .en).map(\.id)
        XCTAssertEqual(german, english, "A language switch keeps the selected topic")
        XCTAssertEqual(Set(german).count, german.count, "Ids are unique")
        XCTAssertEqual(HelpContent.troubleshooting(for: .de).id, HelpContent.troubleshooting(for: .en).id)
        XCTAssertEqual(HelpContent.troubleshooting(for: .en).id, HelpNavigator.Topic.troubleshooting.rawValue)
        XCTAssertFalse(german.contains(HelpNavigator.Topic.troubleshooting.rawValue))
        for topic in [HelpNavigator.Topic.connecting, .subscriptions, .events, .history, .settings] {
            XCTAssertTrue(english.contains(topic.rawValue), "Help link target \(topic) exists")
        }
    }

    func test_helpSearch_matchesSectionText() {
        let topic = HelpContent.troubleshooting(for: .en)
        XCTAssertTrue(topic.matches("badtoomanysessions"))
        XCTAssertFalse(topic.matches("zzz-no-such-text"))
    }
}
