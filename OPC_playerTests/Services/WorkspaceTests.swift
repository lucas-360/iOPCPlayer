//
//  WorkspaceTests.swift
//  OPC_playerTests
//
//  Workspace model: JSON round trip and version, namespace remapping by
//  URI, unknown URIs reported per item, the restore/save rules and the
//  automatic workspace files.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class WorkspaceTests: XCTestCase {
    private let ua = "http://opcfoundation.org/UA/"

    private func sampleServer() -> WorkspaceServer {
        let items = [
            WorkspaceItem(nodeId: "nsu=urn:plant:line1;s=Temperature", displayName: "Temperature",
                          samplingInterval: 100, queueSize: 5, discardOldest: false,
                          filter: OPCUADataChangeFilter(trigger: .statusValueTimestamp, deadbandType: .absolute,
                                                        deadbandValue: 0.5),
                          monitoringMode: .sampling),
            WorkspaceItem(nodeId: "i=2258", displayName: "CurrentTime", samplingInterval: 1000, queueSize: 1),
        ]
        return WorkspaceServer(
            connection: WorkspaceConnection(url: "opc.tcp://PLC1:4840/", securityMode: .signAndEncrypt,
                                            securityPolicyUri: "http://opcfoundation.org/UA/SecurityPolicy#Basic256Sha256",
                                            authentication: .userPassword, username: "operator", readOnly: true,
                                            alias: "Line 1"),
            namespaceUris: [ua, "urn:plant:line1"],
            subscriptions: [
                WorkspaceSubscription(publishingInterval: 250, lifetimeCount: 1200, maxKeepAliveCount: 20,
                                      maxNotificationsPerPublish: 100, priority: 7, publishingEnabled: false, items: items),
                WorkspaceSubscription(publishingInterval: 1000),
            ],
            defaultSubscriptionIndex: 1,
            eventMonitor: WorkspaceEventMonitor(notifier: "i=2253", notifierName: "Server", eventType: "i=2041",
                                                eventTypeName: "BaseEventType", fields: ["1:Custom/1:Id", "Message"],
                                                severityFilterEnabled: true, severityOperator: 4, severityThreshold: "300"),
            loggedNodes: ["nsu=urn:plant:line1;s=Temperature"],
            savedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    // Round trip and version

    func test_document_roundTrip_keepsEverythingAndVersion() throws {
        let document = WorkspaceDocument(servers: [sampleServer()], savedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let data = try document.encoded()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"version\" : 1"))
        XCTAssertTrue(text.contains(WorkspaceFormat.marker))
        XCTAssertFalse(text.contains("\"password\""), "No password field in a workspace")

        let decoded = try WorkspaceDocument.decode(data)
        XCTAssertEqual(decoded, document)
        XCTAssertEqual(decoded.version, WorkspaceFormat.currentVersion)
        XCTAssertEqual(decoded.itemCount, 3, "Two items plus the event monitor")
    }

    func test_decode_refusesNewerVersionAndForeignJSON() {
        let newer = Data(#"{"format":"iOPCPlayer workspace","version":99,"servers":[]}"#.utf8)
        XCTAssertThrowsError(try WorkspaceDocument.decode(newer)) { error in
            XCTAssertEqual(error as? WorkspaceError, .newerVersion(99))
        }
        let foreign = Data(#"{"name":"something else"}"#.utf8)
        XCTAssertThrowsError(try WorkspaceDocument.decode(foreign)) { error in
            XCTAssertEqual(error as? WorkspaceError, .notAWorkspace)
        }
    }

    func test_decode_minimalFileUsesDefaults() throws {
        let json = #"""
        {"format":"iOPCPlayer workspace","version":1,"servers":[
          {"connection":{"url":"opc.tcp://host:4840","securityMode":"quantum"},
           "subscriptions":[{"publishingInterval":500,"items":[{"nodeId":"ns=2;i=7"}]}]}]}
        """#
        let document = try WorkspaceDocument.decode(Data(json.utf8))
        let server = try XCTUnwrap(document.servers.first)
        XCTAssertNil(server.connection.securityMode, "Unknown values fall back to the dialog")
        XCTAssertEqual(server.connection.authentication, .anonymous)
        let item = try XCTUnwrap(server.subscriptions.first?.items.first)
        XCTAssertEqual(item.monitoringMode, .reporting)
        XCTAssertTrue(item.discardOldest)
        XCTAssertEqual(item.filter, .default)
        XCTAssertEqual(server.subscriptions.first?.lifetimeCount, AppSettings.defaultLifetimeCount)
    }

    func test_decode_hugeOrNegativeIntervalsAreClamped() throws {
        let json = #"""
        {"format":"iOPCPlayer workspace","version":1,"servers":[
          {"connection":{"url":"opc.tcp://host:4840"},
           "subscriptions":[{"publishingInterval":1e19,"items":[
             {"nodeId":"i=2258","samplingInterval":1e19},
             {"nodeId":"i=2259","samplingInterval":-5}]},
             {"publishingInterval":-3}]}]}
        """#
        let document = try WorkspaceDocument.decode(Data(json.utf8))
        let subscriptions = try XCTUnwrap(document.servers.first?.subscriptions)
        XCTAssertEqual(subscriptions.first?.publishingInterval, OPCUAService.publishingIntervalRange.upperBound)
        XCTAssertEqual(subscriptions.first?.items.map(\.samplingInterval),
                       [OPCUAService.samplingIntervalRange.upperBound, -1])
        XCTAssertEqual(subscriptions.last?.publishingInterval, AppSettings.clampedPublishingInterval,
                       "A negative interval falls back to the default")
    }

    func test_openConfirmation_listsTheServers() {
        var named = WorkspaceServer(connection: WorkspaceConnection(url: "opc.tcp://plc1:4840"))
        named.connection.alias = "Line 1"
        let servers = [named] + (2...12).map {
            WorkspaceServer(connection: WorkspaceConnection(url: "opc.tcp://plc\($0):4840"))
        }
        let message = WorkspaceFileActions.serverListMessage(servers)
        XCTAssertTrue(message.contains("Line 1 (opc.tcp://plc1:4840)"))
        XCTAssertTrue(message.contains("opc.tcp://plc10:4840"))
        XCTAssertFalse(message.contains("opc.tcp://plc11:4840"), "Up to ten servers are listed")
        XCTAssertTrue(message.contains("12"), "The count is named")
    }

    func test_connectsWithoutDialog_onlyWithoutTrustAndLogin() {
        XCTAssertTrue(WorkspaceConnection(url: "opc.tcp://a", securityMode: WorkspaceConnection.SecurityMode.none).connectsWithoutDialog)
        XCTAssertFalse(WorkspaceConnection(url: "opc.tcp://a", securityMode: .sign).connectsWithoutDialog)
        XCTAssertFalse(WorkspaceConnection(url: "opc.tcp://a", securityMode: WorkspaceConnection.SecurityMode.none,
                                           authentication: .userPassword).connectsWithoutDialog)
        XCTAssertFalse(WorkspaceConnection(url: "opc.tcp://a").connectsWithoutDialog, "Unknown security asks")
        var reverse = WorkspaceConnection(url: "opc.tcp://a", securityMode: WorkspaceConnection.SecurityMode.none)
        reverse.reverseConnect = true
        XCTAssertFalse(reverse.connectsWithoutDialog)
    }

    // Namespaces

    func test_resolve_followsUriToTheNewIndex() {
        let reordered = [ua, "urn:other", "urn:plant:line1"]
        XCTAssertEqual(WorkspaceNodeResolver.resolve("nsu=urn:plant:line1;s=Temperature", namespaces: reordered),
                       .resolved(OPCUANodeId(namespaceIndex: 2, stringId: "Temperature")))
        XCTAssertEqual(WorkspaceNodeResolver.resolve("ns=1;i=5", namespaces: reordered),
                       .resolved(OPCUANodeId(namespaceIndex: 1, numericId: 5)), "Index form is taken as it is")
        XCTAssertEqual(WorkspaceNodeResolver.resolve("nsu=http://opcfoundation.org/UA/;i=2258", namespaces: []),
                       .resolved(OPCUANodeId(numericId: 2258)), "The standard namespace is always 0")
    }

    func test_resolve_unknownUri_isReportedNeverNamespaceZero() {
        XCTAssertEqual(WorkspaceNodeResolver.resolve("nsu=urn:gone;s=X", namespaces: [ua, "urn:plant:line1"]),
                       .unknownNamespace("urn:gone"))
        XCTAssertEqual(WorkspaceNodeResolver.resolve("nsu=urn%3Bescaped;i=1", namespaces: [ua, "urn;escaped"]),
                       .resolved(OPCUANodeId(namespaceIndex: 1, numericId: 1)))
        XCTAssertEqual(WorkspaceNodeResolver.resolve("garbage", namespaces: [ua]), .invalid)
    }

    func test_text_usesUriAndKeepsAMissingNamespace() {
        let node = OPCUANodeId(namespaceIndex: 3, stringId: "Pump")
        XCTAssertEqual(WorkspaceNodeResolver.text(for: node, namespaces: [ua, "a", "b", "urn:p"]), "nsu=urn:p;s=Pump")
        XCTAssertEqual(WorkspaceNodeResolver.text(for: node, namespaces: [ua], missingUri: "urn:old"), "nsu=urn:old;s=Pump")
        XCTAssertEqual(WorkspaceNodeResolver.text(for: OPCUANodeId(numericId: 85), namespaces: [ua]), "i=85")
    }

    func test_plan_remapsReportsUnknownAndSkipsMonitored() {
        var server = sampleServer()
        server.subscriptions[0].items.append(
            WorkspaceItem(nodeId: "nsu=urn:missing;i=1", displayName: "Lost", samplingInterval: 100, queueSize: 1))
        let current = [ua, "urn:new", "urn:plant:line1"]
        let plan = WorkspaceApplyPlan.make(from: server, namespaces: current, alreadyMonitored: ["i=2258"])

        XCTAssertEqual(plan.subscriptions.count, 2, "The empty subscription is kept for a fresh restore")
        let requests = plan.subscriptions[0].requests
        XCTAssertEqual(requests.map(\.nodeId), [OPCUANodeId(namespaceIndex: 2, stringId: "Temperature")])
        XCTAssertEqual(requests.first?.samplingInterval, 100)
        XCTAssertEqual(requests.first?.queueSize, 5)
        XCTAssertEqual(requests.first?.discardOldest, false)
        XCTAssertEqual(requests.first?.mode, .sampling)
        XCTAssertEqual(requests.first?.filter.deadbandType, .absolute)
        XCTAssertEqual(plan.skippedCount, 1, "CurrentTime is monitored already")
        XCTAssertEqual(plan.issues, [WorkspaceIssue(name: "Lost", nodeId: "nsu=urn:missing;i=1",
                                                    reason: .unknownNamespace("urn:missing"))])
        XCTAssertTrue(plan.subscriptions[1].isDefault)
        XCTAssertEqual(plan.loggedNodes, [OPCUANodeId(namespaceIndex: 2, stringId: "Temperature")])

        // Event field keys move with the namespace table.
        XCTAssertEqual(plan.eventMonitor?.fields, ["2:Custom/2:Id", "Message"])
        XCTAssertEqual(plan.eventMonitor?.severityThreshold, "300")

        let additive = WorkspaceApplyPlan.make(from: server, namespaces: current, keepsEmptySubscriptions: false)
        XCTAssertEqual(additive.subscriptions.count, 1, "Adding to a live connection creates no empty subscription")
    }

    func test_plan_eventMonitorWithUnknownTypeIsReported() {
        var server = sampleServer()
        server.eventMonitor?.eventType = "nsu=urn:types;i=1000"
        let plan = WorkspaceApplyPlan.make(from: server, namespaces: [ua, "urn:plant:line1"])
        XCTAssertNil(plan.eventMonitor)
        XCTAssertTrue(plan.issues.contains { $0.reason == .unknownNamespace("urn:types") })
    }

    // Rules

    func test_restoreDecision() {
        XCTAssertEqual(WorkspaceStore.restoreDecision(hasPendingApply: true, planIsEmpty: false, savedItemCount: 0,
                                                      autoRestore: false), .applyPending)
        XCTAssertEqual(WorkspaceStore.restoreDecision(hasPendingApply: false, planIsEmpty: true, savedItemCount: 12,
                                                      autoRestore: false), .offer)
        XCTAssertEqual(WorkspaceStore.restoreDecision(hasPendingApply: false, planIsEmpty: true, savedItemCount: 12,
                                                      autoRestore: true), .restoreAutomatically)
        XCTAssertEqual(WorkspaceStore.restoreDecision(hasPendingApply: false, planIsEmpty: false, savedItemCount: 12,
                                                      autoRestore: true), .nothing, "A manual reconnect kept the items")
        XCTAssertEqual(WorkspaceStore.restoreDecision(hasPendingApply: false, planIsEmpty: true, savedItemCount: 0,
                                                      autoRestore: true), .nothing)
        // A manual reconnect of a decided session, or a restore still running: nothing on top.
        XCTAssertEqual(WorkspaceStore.restoreDecision(hasPendingApply: false, planIsEmpty: true, savedItemCount: 12,
                                                      autoRestore: true, continuesSession: true), .nothing)
        XCTAssertEqual(WorkspaceStore.restoreDecision(hasPendingApply: false, planIsEmpty: true, savedItemCount: 12,
                                                      autoRestore: false, isRestoring: true), .nothing)
        XCTAssertEqual(WorkspaceStore.restoreDecision(hasPendingApply: true, planIsEmpty: true, savedItemCount: 12,
                                                      autoRestore: false, continuesSession: true), .applyPending,
                       "An opened workspace file still applies")
    }

    func test_mayCapture_neverDuringRestoreReconnectOrOffer() {
        XCTAssertTrue(WorkspaceStore.mayCapture(isConnected: true, isRestoring: false, isReconnecting: false,
                                                decided: true, applying: false))
        XCTAssertFalse(WorkspaceStore.mayCapture(isConnected: false, isRestoring: false, isReconnecting: false,
                                                 decided: true, applying: false), "Disconnect empties the plan")
        XCTAssertFalse(WorkspaceStore.mayCapture(isConnected: true, isRestoring: true, isReconnecting: false,
                                                 decided: true, applying: false))
        XCTAssertFalse(WorkspaceStore.mayCapture(isConnected: true, isRestoring: false, isReconnecting: true,
                                                 decided: true, applying: false))
        XCTAssertFalse(WorkspaceStore.mayCapture(isConnected: true, isRestoring: false, isReconnecting: false,
                                                 decided: false, applying: false), "An open offer keeps the file")
        XCTAssertFalse(WorkspaceStore.mayCapture(isConnected: true, isRestoring: false, isReconnecting: false,
                                                 decided: true, applying: true))
        // While an offer waits, the user's changes are saved merged into the
        // offered workspace, also when the last own item was removed again.
        XCTAssertTrue(WorkspaceStore.mayCapture(isConnected: true, isRestoring: false, isReconnecting: false,
                                                decided: false, applying: false, offerPending: true))
        XCTAssertFalse(WorkspaceStore.mayCapture(isConnected: true, isRestoring: true, isReconnecting: false,
                                                 decided: false, applying: false, offerPending: true))
    }

    func test_merging_emptyPlanKeepsTheOfferAndDropsRemovedItems() {
        var offered = sampleServer()
        offered.savedAt = Date(timeIntervalSince1970: 1_767_225_600)
        var current = WorkspaceServer(connection: offered.connection, savedAt: offered.savedAt.addingTimeInterval(86_400))
        XCTAssertEqual(WorkspaceStore.merging(offered, with: current).subscriptions, offered.subscriptions,
                       "An empty plan never replaces the offered workspace")
        XCTAssertEqual(WorkspaceStore.merging(offered, with: current).savedAt, offered.savedAt,
                       "Without own additions the offer keeps the date of its content")
        current.subscriptions = [WorkspaceSubscription(publishingInterval: 500, lifetimeCount: 60, maxKeepAliveCount: 10,
                                                       maxNotificationsPerPublish: 0, priority: 0, items: [
            WorkspaceItem(nodeId: "ns=2;s=Own", displayName: "Own", samplingInterval: 100, queueSize: 1)])]
        XCTAssertEqual(WorkspaceStore.merging(offered, with: current).itemCount, offered.itemCount + 1)
        XCTAssertEqual(WorkspaceStore.merging(offered, with: current).savedAt, current.savedAt,
                       "An own item makes the saved workspace newer")
        current.subscriptions = []
        XCTAssertEqual(WorkspaceStore.merging(offered, with: current).itemCount, offered.itemCount,
                       "An own item removed again is not saved")
        XCTAssertEqual(WorkspaceStore.merging(offered, with: current).savedAt, offered.savedAt)
        current.loggedNodes = ["ns=2;s=Logged"]
        XCTAssertEqual(WorkspaceStore.merging(offered, with: current).savedAt, current.savedAt,
                       "A node marked for logging counts as an own addition")
    }

    func test_serversToContact_withoutWindowsListsEveryServerOnce() {
        let store = WorkspaceStore(directory: FileManager.default.temporaryDirectory, defaults: isolatedDefaults())
        let document = WorkspaceDocument(servers: [
            WorkspaceServer(connection: WorkspaceConnection(url: "opc.tcp://plc1:4840")),
            WorkspaceServer(connection: WorkspaceConnection(url: "opc.tcp://PLC1:4840/")),
            WorkspaceServer(connection: WorkspaceConnection(url: "opc.tcp://plc2:4840")),
        ])
        XCTAssertEqual(store.serversToContact(in: document).map(\.key), ["opc.tcp://plc1:4840", "opc.tcp://plc2:4840"],
                       "Opened from the Finder at launch the user is still asked")
    }

    func test_directConnect_respectsTheSavedProfile() {
        let none = WorkspaceConnection(url: "opc.tcp://plc1:4840", securityMode: WorkspaceConnection.SecurityMode.none)
        XCTAssertTrue(WorkspaceStore.connectsDirectly(none, profile: nil))
        XCTAssertTrue(WorkspaceStore.connectsDirectly(none, profile: ConnectionProfile(url: none.url, securityMode: OPCUAEndpoint.SecurityMode.none,
                                                                                       authType: .anonymous)))
        XCTAssertFalse(WorkspaceStore.connectsDirectly(none, profile: ConnectionProfile(url: none.url, securityMode: .signAndEncrypt)),
                       "A file never lowers the saved security")
        XCTAssertFalse(WorkspaceStore.connectsDirectly(none, profile: ConnectionProfile(url: none.url, authType: .userPassword)))
        XCTAssertFalse(WorkspaceStore.connectsDirectly(none, profile: ConnectionProfile(url: none.url, reversePort: 4841)))
        XCTAssertFalse(WorkspaceStore.connectsDirectly(WorkspaceConnection(url: none.url, securityMode: .sign), profile: nil))

        XCTAssertFalse(WorkspaceStore.directConnectIsReadOnly(none, profile: nil))
        XCTAssertTrue(WorkspaceStore.directConnectIsReadOnly(none, profile: ConnectionProfile(url: none.url, readOnly: true)),
                      "The saved read-only setting stays")
        var readOnlyFile = none
        readOnlyFile.readOnly = true
        XCTAssertTrue(WorkspaceStore.directConnectIsReadOnly(readOnlyFile, profile: ConnectionProfile(url: none.url)))
    }

    func test_applyPlan_reportsUnresolvedLoggedNodes() {
        var server = sampleServer()
        server.loggedNodes = ["nsu=urn:gone;s=A", "i=2258", "not a node id"]
        let plan = WorkspaceApplyPlan.make(from: server, namespaces: ["http://opcfoundation.org/UA/", "urn:plant:line1"])
        XCTAssertEqual(plan.loggedNodes, [OPCUANodeId(numericId: 2258)])
        XCTAssertTrue(plan.issues.contains { $0.nodeId == "nsu=urn:gone;s=A" && $0.reason == .unknownNamespace("urn:gone") })
        XCTAssertTrue(plan.issues.contains { $0.nodeId == "not a node id" && $0.reason == .invalidNodeId })
    }

    // Files

    func test_automaticWorkspace_savedPerServerAndEmptyRemoves() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ws-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "ws-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspaceStore(directory: directory, defaults: defaults)
        let server = sampleServer()

        store.saveAutomatic(server)
        let loaded = try XCTUnwrap(store.savedWorkspace(for: "opc.tcp://plc1:4840"), "Found by the normalized URL")
        XCTAssertEqual(loaded, server)
        XCTAssertNil(store.savedWorkspace(for: "opc.tcp://plc2:4840"))

        var empty = server
        empty.subscriptions = []
        empty.eventMonitor = nil
        empty.loggedNodes = []
        store.saveAutomatic(empty)
        XCTAssertNil(store.savedWorkspace(for: server.key))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.automaticFileURL(for: server.key).path))
    }

    func test_lastSession_isOfferedOnlyWhenEnabled() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ws-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "ws-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspaceStore(directory: directory, defaults: defaults)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try WorkspaceDocument(servers: [sampleServer()]).encoded().write(to: store.lastSessionURL)

        store.restoreLastSessionIfEnabled()
        XCTAssertNil(store.launchSession, "Off by default")

        defaults.set(true, forKey: WorkspaceStore.restoreSessionAtLaunchKey)
        store.restoreLastSessionIfEnabled()
        XCTAssertEqual(store.launchSession?.servers.count, 1)
        XCTAssertNotNil(store.pendingApplies["opc.tcp://plc1:4840"], "Connecting by hand restores the items too")

        store.dismissLaunchSession()
        XCTAssertNil(store.launchSession)
        XCTAssertTrue(store.pendingApplies.isEmpty)
    }
}
