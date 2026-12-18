//
//  CoreAPITests.swift
//  OPC_playerTests
//
//  Core APIs used by the 2.0 user interface, against the in-process simulation
//  server on a free port: multi-node Browse with batched BrowseNext,
//  TranslateBrowsePaths, batched change logging, hidden value watches,
//  server status (also odd values and a server with one subscription slot),
//  model change events, read-only connections, event batches, item keys, the
//  remembered default subscription, moving items, history DeleteAtTime and
//  processed reads, endpoint ApplicationUri and connect failure status.
//  Author: Lucas Abdulwahed
//

import Combine
import Darwin
import XCTest
@testable import OPC_player

@MainActor
final class CoreAPITests: XCTestCase {

    private var server: OPCUASimulationServer!
    private var service: OPCUAService!
    private var port: UInt16 = 0
    private var cancellables = Set<AnyCancellable>()
    /// Settings of every service in a test (marks, remembered default subscription).
    private var defaults: UserDefaults!

    private static let folder = OPCNodeId(namespace: 1, stringId: "Core.Folder")
    private static let value = OPCNodeId(namespace: 1, stringId: "Core.Value")
    private static let history = OPCNodeId(namespace: 1, stringId: "Core.History")
    private static let childCount = 30

    private var url: String { "opc.tcp://localhost:\(port)" }

    override func setUp() async throws {
        try await super.setUp()
        defaults = isolatedDefaults()
        server = OPCUASimulationServer()
        try addFolder(Self.folder)
        for index in 0..<Self.childCount {
            try addVariable(OPCNodeId(namespace: 1, stringId: "Core.Folder.V\(index)"), parent: Self.folder,
                            name: "V\(index)")
        }
        try addVariable(Self.value, parent: OPCNodeId.objectsFolder(), name: "Value")
        try addVariable(Self.history, parent: OPCNodeId.objectsFolder(), name: "History", historizing: true)
        port = try Self.freePort()
        try server.start(onPort: port)
        XCTAssertEqual(server.loadFailureDescriptions, [], "Test nodes must load")
        service = try await connectedService()
    }

    override func tearDown() async throws {
        cancellables.removeAll()
        await service?.disconnect()
        service = nil
        server?.stop()
        server = nil
        try await super.tearDown()
    }

    // Multi-node Browse

    func test_browseMultiple_isOneToOneWithPerNodeStatusAndLimit() async throws {
        let unknown = OPCUANodeId(namespaceIndex: 1, stringId: "Core.Missing")
        let folder = OPCUANodeId(from: Self.folder)
        let results = await service.browseMultiple([folder, .objects, unknown], limitPerNode: 10)
        XCTAssertEqual(results.count, 3)

        let limited = try results[0].get()
        XCTAssertEqual(limited.references.count, 10)
        XCTAssertTrue(limited.truncated)
        XCTAssertTrue(try results[1].get().references.contains { $0.nodeId == folder })
        guard case .failure(let error) = results[2] else { return XCTFail("Unknown node must fail alone") }
        XCTAssertTrue(error.localizedDescription.contains("BadNodeIdUnknown"), error.localizedDescription)

        let all = try await service.browseMultiple([folder], limitPerNode: 0)[0].get()
        XCTAssertEqual(all.references.count, Self.childCount)
        XCTAssertFalse(all.truncated)
    }

    func test_browseMultiple_pagesByTheLimitAndRetriesNodesWithoutContinuationPoints() async throws {
        // open62541 keeps 5 continuation points per session. Pages of the
        // limit (4 of 30 children) need one per node: the nodes past the
        // fifth get BadNoContinuationPoints and are browsed again alone.
        let folder = OPCUANodeId(from: Self.folder)
        let results = await service.browseMultiple(Array(repeating: folder, count: 8), limitPerNode: 4)
        XCTAssertEqual(results.count, 8)
        for result in results {
            let page = try result.get()
            XCTAssertEqual(page.references.count, 4)
            XCTAssertTrue(page.truncated)
        }
    }

    func test_bridgeBrowseMultiple_drainsAndReleasesContinuationPoints() throws {
        let client = OPCUAClient()
        defer { client.disconnect() }
        try client.connect(toEndpoint: url)
        func description(_ node: OPCNodeId) -> OPCBrowseDescription {
            let desc = OPCBrowseDescription(nodeId: node)
            desc.referenceTypeId = OPCNodeId(namespace: 0, numericId: 33)
            desc.includeSubtypes = true
            desc.browseDirection = .forward
            return desc
        }
        // Pages of 4 references, 2 nodes per Browse request: every page after
        // the first is a batched BrowseNext.
        let drained = try client.browseMultiple([description(Self.folder), description(Self.folder),
                                                 description(OPCNodeId.objectsFolder())],
                                                maxReferencesPerNode: 4, maxTotalPerNode: 0, maxNodesPerBrowse: 2)
        XCTAssertEqual(drained.count, 3)
        XCTAssertEqual(drained[0].references.count, Self.childCount)
        XCTAssertEqual(drained[1].references.count, Self.childCount)
        XCTAssertTrue(drained.allSatisfy { $0.status.isGood() && !$0.truncated && $0.continuationPoint == nil })

        // Stopping at a limit releases the points: far more stops than any
        // server keeps continuation points for.
        for _ in 0..<40 {
            let cut = try client.browseMultiple([description(Self.folder)], maxReferencesPerNode: 4,
                                                maxTotalPerNode: 6, maxNodesPerBrowse: 0)
            XCTAssertEqual(cut[0].references.count, 6)
            XCTAssertTrue(cut[0].truncated)
            XCTAssertTrue(cut[0].status.isGood(), cut[0].status.toString())
        }
    }

    // TranslateBrowsePaths

    func test_translateBrowsePath_returnsEveryNodeOnThePath() async throws {
        let path = try await service.translateBrowsePath(start: OPCUANodeId(numericId: 84), segments: [
            OPCUAQualifiedName(name: "Objects"),
            OPCUAQualifiedName(namespaceIndex: 1, name: "Folder"),
            OPCUAQualifiedName(namespaceIndex: 1, name: "V3"),
        ])
        XCTAssertEqual(path, [.objects, OPCUANodeId(from: Self.folder),
                              OPCUANodeId(namespaceIndex: 1, stringId: "Core.Folder.V3")])

        do {
            _ = try await service.translateBrowsePath(start: .objects, segments: [
                OPCUAQualifiedName(namespaceIndex: 1, name: "Folder"), OPCUAQualifiedName(namespaceIndex: 1, name: "Nope"),
            ])
            XCTFail("A missing segment must throw")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("1:Nope"), error.localizedDescription)
        }
        let empty = try await service.translateBrowsePath(start: .objects, segments: [])
        XCTAssertEqual(empty, [])
    }

    // Change logging

    func test_setLoggingBatch_publishesOnceAndSavesDebounced() async throws {
        var emissions = 0
        service.$loggedNodeIds.dropFirst().sink { _ in emissions += 1 }.store(in: &cancellables)
        let nodes = (0..<50).map { OPCUANodeId(namespaceIndex: 1, stringId: "Core.Folder.V\($0 % Self.childCount)") }
        service.setLogging(true, for: nodes)
        XCTAssertEqual(emissions, 1)
        XCTAssertEqual(service.loggedNodeIds.count, Self.childCount)
        XCTAssertTrue(service.isLogged(nodes[3]))
        XCTAssertNil(storedLoggedNodes(), "Saved later, not per call")

        service.setLogging(false, for: Array(nodes.prefix(10)))
        XCTAssertEqual(emissions, 2)
        service.setLogging(false, for: Array(nodes.prefix(10)))
        XCTAssertEqual(emissions, 2, "No change, no publish")
        try await waitUntil(timeout: .seconds(3)) { self.storedLoggedNodes() != nil }
        XCTAssertEqual(storedLoggedNodes()?.count, Self.childCount - 10)

        // A disconnect writes a pending save at once.
        service.setLogging(true, for: [OPCUANodeId(from: Self.value)])
        let url = try XCTUnwrap(service.endpointUrl)
        await service.disconnect()
        let all = defaults.dictionary(forKey: "loggedNodesByServer") as? [String: [String]]
        XCTAssertEqual(all?[url]?.count, Self.childCount - 9)
    }

    // Hidden value watch

    func test_watchValues_deliversQueuedValuesOutsideThePlan() async throws {
        await service.hiddenMonitoringReady()
        let revision = service.planRevision
        let node = OPCUANodeId(from: Self.value)
        let watch = try await service.watchValues([node], samplingInterval: 0, queueSize: 20)
        XCTAssertTrue(watch.failedNodes.isEmpty)
        XCTAssertTrue(service.subscriptions.isEmpty, "Not a user subscription")
        XCTAssertEqual(service.planRevision, revision, "Not in the plan")

        let collector = WatchCollector(watch)
        // Several writes within one publishing interval all arrive.
        try await writeInt32s([11, 12, 13], to: Self.value)
        try await waitUntil(timeout: .seconds(10)) { collector.values(of: node).contains(13) }
        XCTAssertTrue([11, 12, 13].allSatisfy(collector.values(of: node).contains), "\(collector.values(of: node))")
        XCTAssertTrue(service.recentDataChanges.isEmpty, "Never in the data change log")

        // Re-created after a manual reconnect.
        try await service.reconnectPreservingSubscriptions()
        await service.hiddenMonitoringReady()
        try await writeInt32s([42], to: Self.value)
        try await waitUntil(timeout: .seconds(10)) { collector.values(of: node).contains(42) }

        let count = service.watchCount
        watch.cancel()
        try await waitUntil(timeout: .seconds(3)) { self.service.watchCount == count - 1 && collector.isFinished }
    }

    func test_watchValues_endsWhenReleasedAndTakesTheEmptyHiddenSubscriptionAlong() async throws {
        await service.disconnect()
        service = TestEnvironment.service(defaults)
        service.persistToDatabase = false
        service.monitorsServerStatus = false
        try await service.connect(to: url, configuration: Self.noneConfiguration)
        await service.hiddenMonitoringReady()
        XCTAssertFalse(service.hasHiddenSubscription, "No status watch, no hidden subscription")

        var watch: ValueWatch? = try await service.watchValues([OPCUANodeId(from: Self.value)])
        XCTAssertNotNil(watch?.id)
        XCTAssertEqual(service.watchCount, 1)
        XCTAssertTrue(service.hasHiddenSubscription)
        watch = nil
        try await waitUntil(timeout: .seconds(3)) { self.service.watchCount == 0 }
        try await waitUntil(timeout: .seconds(3)) { !self.service.hasHiddenSubscription }

        // A later watch gets a new hidden subscription.
        let next = try await service.watchValues([OPCUANodeId(from: Self.value)])
        XCTAssertTrue(service.hasHiddenSubscription)
        next.cancel()
    }

    func test_watchValues_followsANewSession() async throws {
        let node = OPCUANodeId(from: Self.value)
        let watch = try await service.watchValues([node], queueSize: 5)
        let collector = WatchCollector(watch)
        let generation = service.sessionGeneration

        // A new server instance: the old session and its hidden subscription are gone.
        server.stop()
        try await waitUntil { self.service.isReconnecting }
        server = OPCUASimulationServer()
        try addVariable(Self.value, parent: OPCNodeId.objectsFolder(), name: "Value")
        try server.start(onPort: port)
        try await waitUntil { self.service.sessionGeneration > generation }
        await service.hiddenMonitoringReady()

        try await writeInt32s([77], to: Self.value)
        try await waitUntil(timeout: .seconds(10)) { collector.values(of: node).contains(77) }
        try await waitUntil(timeout: .seconds(10)) { self.service.serverState == 0 }
        XCTAssertTrue(service.subscriptions.isEmpty)
        watch.cancel()
    }

    func test_watchValues_endsOnDisconnectAndRefusesUnknownNodes() async throws {
        do {
            _ = try await service.watchValues([OPCUANodeId(namespaceIndex: 1, stringId: "Core.Missing")])
            XCTFail("No node could be watched")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("BadNodeIdUnknown"), error.localizedDescription)
        }
        let watch = try await service.watchValues([OPCUANodeId(from: Self.value),
                                                   OPCUANodeId(namespaceIndex: 1, stringId: "Core.Missing")])
        XCTAssertEqual(watch.failedNodes.keys.map(\.identifier), ["Core.Missing"])
        let collector = WatchCollector(watch)
        await service.disconnect()
        try await waitUntil(timeout: .seconds(3)) { collector.isFinished }
        XCTAssertEqual(service.watchCount, 0)
    }

    // Server status

    func test_serverStatus_isWatchedAndShutdownIsPublished() async throws {
        await service.hiddenMonitoringReady()
        try await waitUntil(timeout: .seconds(10)) { self.service.serverState == 0 }
        XCTAssertNil(service.serverShutdown)
        XCTAssertTrue(service.subscriptions.isEmpty)

        let now = Date()
        service.applyServerStatus([
            OPCUANodeId(numericId: 2259): [value(.int32(4))],
            OPCUANodeId(numericId: 2992): [value(.uint32(30))],
            OPCUANodeId(numericId: 2993): [value(.localizedText("Maintenance"))],
        ], now: now)
        XCTAssertEqual(service.serverState, 4)
        XCTAssertEqual(service.serverShutdown,
                       ServerShutdownNotice(secondsTillShutdown: 30, reason: "Maintenance", announcedAt: now))
        XCTAssertEqual(service.serverShutdown?.shutdownAt, now.addingTimeInterval(30))
        // A batch with only the State keeps the countdown.
        service.applyServerStatus([OPCUANodeId(numericId: 2259): [value(.int32(4))]], now: now.addingTimeInterval(5))
        XCTAssertEqual(service.serverShutdown?.announcedAt, now)
        service.applyServerStatus([OPCUANodeId(numericId: 2259): [value(.int32(0))],
                                   OPCUANodeId(numericId: 2992): [value(.uint32(0))]])
        XCTAssertNil(service.serverShutdown)
    }

    func test_serverStatus_neverTrapsOnOddServerValues() {
        // NaN, infinities and values beyond Int64 come from buggy servers.
        service.applyServerStatus([OPCUANodeId(numericId: 2259): [value(.double(.nan))],
                                   OPCUANodeId(numericId: 2992): [value(.double(.infinity))]])
        service.applyServerStatus([OPCUANodeId(numericId: 2259): [value(.uint64(.max))],
                                   OPCUANodeId(numericId: 2992): [value(.uint64(.max))]])
        XCTAssertEqual(service.serverState, Int32.max)
        XCTAssertEqual(service.serverShutdown?.secondsTillShutdown, UInt32.max)
        service.applyServerStatus([OPCUANodeId(numericId: 2259): [value(.float(-.infinity))],
                                   OPCUANodeId(numericId: 2992): [value(.double(-1e300))]])
        XCTAssertEqual(service.serverState, Int32.max, "A non-finite state is ignored")
        XCTAssertEqual(service.serverShutdown?.secondsTillShutdown, nil, "Negative countdown is 0")
        service.applyServerStatus([OPCUANodeId(numericId: 2259): [value(.double(1e300))]])
        XCTAssertEqual(service.serverState, Int32.max)
        service.applyServerStatus([OPCUANodeId(numericId: 2259): [value(.double(0.9))]])
        XCTAssertEqual(service.serverState, 0)
        XCTAssertNil(service.serverShutdown)

        XCTAssertNil(OPCUAService.wholeNumber(.double(.nan)))
        XCTAssertNil(OPCUAService.wholeNumber(.string("4")))
        XCTAssertEqual(OPCUAService.wholeNumber(.double(-.greatestFiniteMagnitude)), .min)
        XCTAssertEqual(OPCUAService.wholeNumber(.uint64(.max)), .max)
    }

    func test_subscriptionLimit_userPlanComesBeforeTheHiddenSubscription() async throws {
        // An embedded server that allows a single subscription per session.
        try await restartServer(maxSubscriptionsPerSession: 1)
        await service.hiddenMonitoringReady()
        XCTAssertTrue(service.hasHiddenSubscription)
        try await waitUntil(timeout: .seconds(10)) { self.service.serverState == 0 }

        // The user's subscription takes the hidden one's slot.
        let subscriptionId = try await service.createSubscription(publishingInterval: 500)
        XCTAssertEqual(service.subscriptions.map(\.id), [subscriptionId])
        XCTAssertFalse(service.hasHiddenSubscription)
        try await waitUntil(timeout: .seconds(10)) { self.service.serverState == 0 }
        do {
            _ = try await service.watchValues([OPCUANodeId(numericId: 2258)])
            XCTFail("No slot left for a watch")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("BadTooManySubscriptions"), error.localizedDescription)
        }

        // A new session restores the plan first; the status is polled.
        let generation = service.sessionGeneration
        server.stop()
        try await waitUntil { self.service.isReconnecting }
        XCTAssertNil(service.serverState, "No session, no state")
        server = OPCUASimulationServer()
        server.setMaxSubscriptionsPerSession(1)
        try server.start(onPort: port)
        try await waitUntil { self.service.sessionGeneration > generation }
        await service.hiddenMonitoringReady()
        XCTAssertEqual(service.subscriptions.count, 1)
        XCTAssertNil(service.subscriptions.first?.lostReason)
        XCTAssertFalse(service.hasHiddenSubscription)
        try await waitUntil(timeout: .seconds(10)) { self.service.serverState == 0 }
    }

    // Read-only

    func test_readOnly_blocksChangesCentrally() async throws {
        let node = OPCUANodeId(from: Self.value)
        service.isReadOnly = true
        await assertReadOnly { try await self.service.writeValue(OPCUAVariant(value: Int32(1), type: .int32), to: node) }
        await assertReadOnly(expectBlocked: false) {
            _ = try await self.service.callMethod(methodId: OPCUANodeId(numericId: 11492), objectId: .server,
                                                  arguments: [OPCUAVariant(value: UInt32(1), type: .uint32)])
        }
        await assertReadOnly {
            _ = try await self.service.callMethod(methodId: OPCUANodeId(namespaceIndex: 1, stringId: "M"),
                                                  objectId: .objects, arguments: [])
        }
        await assertReadOnly {
            try await self.service.addObjectNode(parent: .objects, requestedId: nil, browseName: "X", browseNameNs: 1,
                                                 displayName: "X")
        }
        await assertReadOnly { try await self.service.deleteNode(node) }
        await assertReadOnly {
            try await self.service.historyUpdateInsert(nodeId: OPCUANodeId(from: Self.history),
                                                       value: OPCUAVariant(value: Int32(1), type: .int32), sourceTime: .now)
        }
        await assertReadOnly {
            try await self.service.deleteHistoryAtTime(nodeId: OPCUANodeId(from: Self.history), times: [.now])
        }
        // Reads stay possible; the flag survives a reconnect.
        _ = try await service.readValue(of: node)
        try await service.reconnectPreservingSubscriptions()
        XCTAssertTrue(service.isReadOnly)
        service.isReadOnly = false
        try await service.writeValue(OPCUAVariant(value: Int32(7), type: .int32), to: node)
    }

    func test_mainViewModel_mirrorsReadOnlyAndRecording() async throws {
        let defaults = isolatedDefaults()
        let main = TestEnvironment.mainViewModel(defaults)
        main.isReadOnly = true
        XCTAssertTrue(main.opcuaService.isReadOnly, "Settable before connecting")
        main.opcuaService.isReadOnly = false
        XCTAssertFalse(main.isReadOnly)

        // Toggling remembers the choice for new connections, in the view
        // model's own settings.
        XCTAssertFalse(main.persistToDatabase, "Test settings start without recording")
        main.persistToDatabase = true
        XCTAssertTrue(main.opcuaService.persistToDatabase)
        XCTAssertTrue(defaults.bool(forKey: AppSettings.recordHistoryKey))
        main.opcuaService.persistToDatabase.toggle()
        XCTAssertFalse(main.persistToDatabase)
        XCTAssertFalse(defaults.bool(forKey: AppSettings.recordHistoryKey))
        XCTAssertFalse(main.isReconnectStopped)
    }

    // Model change notification

    func test_addressSpaceGeneration_followsOwnNodeManagement() async throws {
        let before = service.addressSpaceGeneration
        let added = try await service.addObjectNode(parent: .objects, requestedId: nil, browseName: "Added",
                                                    browseNameNs: 1, displayName: "Added")
        XCTAssertEqual(service.addressSpaceGeneration, before + 1)
        try await service.deleteNode(added)
        // Within a second: coalesced, then bumped once more.
        try await waitUntil(timeout: .seconds(3)) { self.service.addressSpaceGeneration == before + 2 }
    }

    func test_modelChangeEvents_bumpTheGenerationAndStayOutOfTheEventLog() async throws {
        await service.hiddenMonitoringReady()
        var published = 0
        service.$latestEvents.dropFirst().sink { _ in published += 1 }.store(in: &cancellables)
        // GeneralModelChangeEvents on the Server object every 100 ms.
        server.setSimulationInterval(100)
        server.setEventSimulationType(OPCNodeId(namespace: 0, numericId: 2133), source: nil)
        let before = service.addressSpaceGeneration
        server.setSimulateEvents(true)
        try await waitUntil(timeout: .seconds(10)) { self.service.addressSpaceGeneration >= before + 2 }
        XCTAssertTrue(service.recentEvents.isEmpty, "Only the hidden monitor saw them")
        XCTAssertEqual(published, 0)
        XCTAssertTrue(service.subscriptions.isEmpty)
    }

    // Event batches and item keys

    func test_latestEvents_carriesEachBatchOldestFirst() async throws {
        server.setSimulationInterval(100)
        server.setSimulateEvents(true)
        let subscriptionId = try await service.createSubscription(publishingInterval: 100)
        _ = try await service.startEventMonitor(EventMonitorRequest(), in: subscriptionId)
        var batches: [[OPCUAEvent]] = []
        service.$latestEvents.dropFirst().sink { if !$0.isEmpty { batches.append($0) } }.store(in: &cancellables)
        try await waitUntil(timeout: .seconds(10)) { batches.count >= 2 }
        XCTAssertEqual(service.recentEvents.first?.id, batches.last?.last?.id, "Newest event first in the log")
        for batch in batches {
            XCTAssertEqual(batch.map(\.timestamp), batch.map(\.timestamp).sorted(), "Chronological per batch")
        }
        service.clearRecentEvents()
        XCTAssertTrue(service.latestEvents.isEmpty)
    }

    func test_dataChange_carriesTheItemKey() async throws {
        let node = OPCUANodeId(from: Self.value)
        let first = try await service.createSubscription(publishingInterval: 100)
        let second = try await service.createSubscription(publishingInterval: 100)
        let a = try await service.createMonitoredItem(nodeId: node, displayName: "A", subscriptionId: first,
                                                      samplingInterval: 0, queueSize: 5)
        let b = try await service.createMonitoredItem(nodeId: node, displayName: "B", subscriptionId: second,
                                                      samplingInterval: 0, queueSize: 5)
        try await writeInt32s([5], to: Self.value)
        try await waitUntil(timeout: .seconds(10)) {
            let keys = Set(self.service.recentDataChanges.filter { $0.value.value.description == "5" }.compactMap(\.itemKey))
            return keys == [a.id, b.id]
        }
    }

    // Default subscription and moving items

    func test_defaultSubscription_isRememberedAcrossReconnects() async throws {
        _ = try await service.createSubscription(publishingInterval: 500)
        let chosen = try await service.createSubscription(publishingInterval: 1000)
        service.defaultSubscriptionId = chosen
        let stored = defaults.dictionary(forKey: "defaultSubscriptionByServer") as? [String: String]
        XCTAssertNotNil(stored?[url] ?? stored?[service.endpointUrl ?? ""])

        try await service.reconnectPreservingSubscriptions()
        let target = try XCTUnwrap(service.subscriptions.first { $0.publishingInterval == 1000 })
        XCTAssertEqual(service.defaultSubscriptionId, target.id)

        try await service.deleteSubscription(target.id)
        XCTAssertNil(service.defaultSubscriptionId)
        let after = defaults.dictionary(forKey: "defaultSubscriptionByServer") as? [String: String]
        XCTAssertNil(after?[service.endpointUrl ?? ""], "Forgotten with its subscription")
    }

    func test_defaultSubscription_isSelectedAgainAfterAFreshConnect() async throws {
        _ = try await service.createSubscription(publishingInterval: 500)
        let chosen = try await service.createSubscription(publishingInterval: 1000)
        service.defaultSubscriptionId = chosen

        // A fresh connect (as after a relaunch): no plan, new ids.
        await service.disconnect()
        try await service.connect(to: url, configuration: Self.noneConfiguration)
        XCTAssertNil(service.defaultSubscriptionId)
        _ = try await service.createSubscription(publishingInterval: 500)
        XCTAssertNil(service.defaultSubscriptionId, "Not the remembered position")
        let again = try await service.createSubscription(publishingInterval: 1000)
        XCTAssertEqual(service.defaultSubscriptionId, again)

        // Deleting one in front keeps the entry pointing at the same one.
        let first = try XCTUnwrap(service.subscriptions.first { $0.publishingInterval == 500 }?.id)
        try await service.deleteSubscription(first)
        XCTAssertEqual(service.defaultSubscriptionId, again)
        let key = try XCTUnwrap(service.endpointUrl)
        let stored = defaults.dictionary(forKey: "defaultSubscriptionByServer") as? [String: String]
        XCTAssertEqual(stored?[key], "0:1000.0")

        // Clearing the choice forgets it.
        service.defaultSubscriptionId = nil
        XCTAssertNil((defaults.dictionary(forKey: "defaultSubscriptionByServer") as? [String: String])?[key])
    }

    func test_moveMonitoredItems_mergesKeysOfOneNode() async throws {
        let first = try await service.createSubscription(publishingInterval: 500)
        let second = try await service.createSubscription(publishingInterval: 500)
        let target = try await service.createSubscription(publishingInterval: 1000)
        let node = OPCUANodeId(from: Self.value)
        let a = try await service.createMonitoredItem(nodeId: node, displayName: "A", subscriptionId: first)
        let b = try await service.createMonitoredItem(nodeId: node, displayName: "B", subscriptionId: second)
        let results = try await service.moveMonitoredItems([a.id, b.id], to: target)
        let movedA = try results[0].get(), movedB = try results[1].get()
        XCTAssertEqual(movedA.id, movedB.id, "One item for both keys")
        XCTAssertEqual(service.subscriptions.first { $0.id == target }?.monitoredItems.count, 1)
        XCTAssertEqual(service.subscriptions.filter { $0.id != target }.flatMap(\.monitoredItems).count, 0)
    }

    func test_moveMonitoredItems_recreatesInTargetAndPublishesRemap() async throws {
        let source = try await service.createSubscription(publishingInterval: 500)
        let target = try await service.createSubscription(publishingInterval: 1000)
        let item = try await service.createMonitoredItem(nodeId: OPCUANodeId(from: Self.value), displayName: "Value",
                                                         subscriptionId: source, samplingInterval: 123, queueSize: 3)
        let twin = try await service.createMonitoredItem(nodeId: OPCUANodeId(numericId: 2258), displayName: "Time",
                                                         subscriptionId: source)
        let existing = try await service.createMonitoredItem(nodeId: OPCUANodeId(numericId: 2258), displayName: "Time",
                                                             subscriptionId: target)
        var remaps: [MonitoredItemRemap] = []
        service.$monitoredItemRemap.compactMap { $0 }.sink { remaps.append($0) }.store(in: &cancellables)

        let results = try await service.moveMonitoredItems(
            [item.id, twin.id, OPCUAMonitoredItem.Key(subscriptionId: source, monitoredItemId: 999_999)], to: target)
        let moved = try results[0].get()
        XCTAssertEqual(moved.subscriptionId, target)
        XCTAssertEqual(moved.displayName, "Value")
        XCTAssertEqual(moved.queueSize, 3)
        XCTAssertEqual(try results[1].get().id, existing.id, "Merged into the target's item of the same node")
        guard case .failure = results[2] else { return XCTFail("Unknown key fails alone") }

        XCTAssertEqual(service.subscriptions.first { $0.id == source }?.monitoredItems.count, 0)
        XCTAssertEqual(service.subscriptions.first { $0.id == target }?.monitoredItems.count, 2)
        XCTAssertEqual(remaps.last?.map(item.id), moved.id)
        XCTAssertEqual(remaps.last?.map(twin.id), existing.id)
    }

    // History

    func test_deleteHistoryAtTime_andProcessedRead_reachTheServer() async throws {
        let node = OPCUANodeId(from: Self.history)
        let start = Date()
        try await writeInt32s([1, 2, 3], to: Self.history, pause: .milliseconds(20))
        let end = Date()

        // open62541's in-memory history backend has neither DeleteAtTime nor
        // processed reads (BadNotSupported). A backend that has them answers
        // per time / with values.
        do {
            let statuses = try await service.deleteHistoryAtTime(nodeId: node, times: [start, end])
            XCTAssertEqual(statuses.count, 2, "One status per time")
        } catch OPCUAError.operationFailed(let message) {
            XCTAssertTrue(message.contains("BadNotSupported"), message)
        }
        do {
            let processed = try await service.readHistoryProcessed(nodeId: node, startTime: start, endTime: end,
                                                                   processingInterval: 1, aggregate: .average)
            XCTAssertFalse(processed.values.isEmpty)
        } catch OPCUAError.operationFailed(let message) {
            let unsupported = ["BadNotSupported", "BadHistoryOperationUnsupported", "BadAggregateNotSupported"]
            XCTAssertTrue(unsupported.contains { message.contains($0) }, message)
        }
        let none = try await service.deleteHistoryAtTime(nodeId: node, times: [])
        XCTAssertTrue(none.isEmpty)
        XCTAssertEqual(HistoryAggregate.average.nodeId, OPCUANodeId(numericId: 2342))
        XCTAssertEqual(HistoryAggregate.common.first?.name, String(localized: "Average"))
        XCTAssertEqual(HistoryAggregate(OPCUANodeId(numericId: 9999)).name, "i=9999")
    }

    // Endpoints and connect failures

    func test_endpoints_carryTheServerApplicationUri() async throws {
        let endpoints = try await OPCUAService.discoverEndpoints(at: url)
        XCTAssertFalse(endpoints.isEmpty)
        let uri = try XCTUnwrap(service.serverInfo?.applicationUri)
        XCTAssertTrue(endpoints.allSatisfy { $0.serverApplicationUri == uri }, "\(endpoints.map(\.serverApplicationUri))")
    }

    func test_failedConnect_publishesItsStatus() async throws {
        let other = TestEnvironment.service()
        other.persistToDatabase = false
        var config = OPCUAClientConfiguration()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        config.connectTimeout = 2000
        let closedPort = try Self.freePort()
        do {
            try await other.connect(to: "opc.tcp://127.0.0.1:\(closedPort)", configuration: config)
            XCTFail("Nothing listens there")
        } catch {
            XCTAssertEqual(other.lastConnectStatus?.isBad, true, "\(String(describing: other.lastConnectStatus))")
        }
        try await other.connect(to: url, configuration: config)
        XCTAssertNil(other.lastConnectStatus)
        await other.disconnect()
    }

    func test_reconnectWithConfiguration_keepsSubscriptions() async throws {
        _ = try await service.createSubscription(publishingInterval: 500)
        var config = OPCUAClientConfiguration()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        config.requestTimeout = 7000
        try await service.reconnectPreservingSubscriptions(configuration: config)
        XCTAssertTrue(service.isConnected)
        XCTAssertEqual(service.subscriptions.count, 1)
    }

    // Helpers

    private static var noneConfiguration: OPCUAClientConfiguration {
        var config = OPCUAClientConfiguration()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        return config
    }

    private func connectedService() async throws -> OPCUAService {
        let service = TestEnvironment.service(defaults)
        service.persistToDatabase = false
        try await service.connect(to: url, configuration: Self.noneConfiguration)
        return service
    }

    /// A fresh server on the same port and a fresh connection to it.
    private func restartServer(maxSubscriptionsPerSession: UInt32) async throws {
        await service.disconnect()
        server.stop()
        server = OPCUASimulationServer()
        server.setMaxSubscriptionsPerSession(maxSubscriptionsPerSession)
        try addVariable(Self.value, parent: OPCNodeId.objectsFolder(), name: "Value")
        try server.start(onPort: port)
        service = try await connectedService()
    }

    private func value(_ typed: VariantValue) -> OPCUADataValue {
        let type: OPCUABuiltinType = switch typed {
        case .int32: .int32
        case .uint32: .uint32
        case .uint64: .uint64
        case .float: .float
        case .double: .double
        default: .localizedText
        }
        return OPCUADataValue(value: OPCUAVariant(typedValue: typed, type: type))
    }

    private func storedLoggedNodes() -> [String]? {
        guard let url = service.endpointUrl else { return nil }
        return (defaults.dictionary(forKey: "loggedNodesByServer") as? [String: [String]])?[url]
    }

    private func writeInt32s(_ values: [Int32], to node: OPCNodeId, pause: Duration = .zero) async throws {
        let client = OPCUAClient()
        defer { client.disconnect() }
        try client.connect(toEndpoint: url)
        for value in values {
            try client.writeValue(OPCVariant(int32: value), toNode: node)
            if pause > .zero { try await Task.sleep(for: pause) }
        }
    }

    private func assertReadOnly(expectBlocked: Bool = true, file: StaticString = #filePath, line: UInt = #line,
                                _ body: () async throws -> Void) async {
        do {
            try await body()
            if expectBlocked { XCTFail("Must be refused", file: file, line: line) }
        } catch OPCUAError.readOnly {
            if !expectBlocked { XCTFail("Read-like call must stay allowed", file: file, line: line) }
        } catch {
            if expectBlocked { XCTFail("Expected readOnly, got \(error)", file: file, line: line) }
        }
    }

    /// Collects a watch's values on the main actor.
    @MainActor
    private final class WatchCollector {
        private(set) var received: [OPCUANodeId: [OPCUADataValue]] = [:]
        private(set) var isFinished = false
        private var task: Task<Void, Never>?

        init(_ watch: ValueWatch) {
            task = Task { @MainActor [weak self] in
                for await batch in watch.values {
                    for (node, values) in batch { self?.received[node, default: []] += values }
                }
                self?.isFinished = true
            }
        }

        func values(of node: OPCUANodeId) -> [Int32] {
            (received[node] ?? []).compactMap {
                if case .int32(let value) = $0.value.typedValue { value } else { nil }
            }
        }
    }

    private func addFolder(_ nodeId: OPCNodeId) throws {
        let descriptor = OPCServerNodeDescriptor()
        descriptor.nodeId = nodeId
        descriptor.browseName = "Folder"
        descriptor.browseNameNamespace = 1
        descriptor.displayName = "Folder"
        descriptor.nodeClass = .object
        descriptor.parentNodeId = OPCNodeId.objectsFolder()
        descriptor.referenceToParent = OPCNodeId(namespace: 0, numericId: 35)
        descriptor.typeDefinition = OPCNodeId(namespace: 0, numericId: 61)
        try server.addNode(descriptor)
    }

    private func addVariable(_ nodeId: OPCNodeId, parent: OPCNodeId, name: String, historizing: Bool = false) throws {
        let descriptor = OPCServerNodeDescriptor()
        descriptor.nodeId = nodeId
        descriptor.browseName = name
        descriptor.browseNameNamespace = 1
        descriptor.displayName = name
        descriptor.nodeClass = .variable
        descriptor.parentNodeId = parent
        descriptor.referenceToParent = OPCNodeId(namespace: 0, numericId: parent.isEqual(OPCNodeId.objectsFolder()) ? 35 : 47)
        descriptor.typeDefinition = OPCNodeId(namespace: 0, numericId: 63)
        descriptor.dataType = OPCNodeId(namespace: 0, numericId: 6)
        descriptor.valueRank = -1
        descriptor.accessLevel = historizing ? 0x0F : 3
        descriptor.historizing = historizing
        try server.addNode(descriptor)
    }

    private func waitUntil(timeout: Duration = .seconds(30), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Condition not met in time") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// A port the kernel just handed out (bound to 0, then released).
    static func freePort() throws -> UInt16 {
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
