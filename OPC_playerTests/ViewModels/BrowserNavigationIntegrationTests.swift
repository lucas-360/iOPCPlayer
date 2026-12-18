//
//  BrowserNavigationIntegrationTests.swift
//  OPC_playerTests
//
//  BrowseViewModel against the in-process simulation server (free random
//  port): nodes reached by NodeId get their tree path, method state never
//  survives a selection change, refresh keeps the tree, expand to level
//  loads levels, BrowsePaths resolve and the server search finds nodes
//  outside the loaded tree.
//  Author: Lucas Abdulwahed
//

import XCTest
import Observation
@testable import OPC_player

@MainActor
final class BrowserNavigationIntegrationTests: XCTestCase {

    private static let nsA = "http://example.com/iopcplayer/test/browser/A/"
    private static let nsB = "http://example.com/iopcplayer/test/browser/B/"

    private let device = OPCUANodeId(namespaceIndex: 1, numericId: 1000)
    private let speed = OPCUANodeId(namespaceIndex: 2, numericId: 2000)
    private let reset = OPCUANodeId(namespaceIndex: 1, numericId: 1005)
    private let deep = OPCUANodeId(namespaceIndex: 1, numericId: 1102)

    private var service: SimulationServerService?
    private var main: MainViewModel?

    override func tearDown() async throws {
        if let main { await main.opcuaService.disconnect() }
        if let service { await service.stop() }
        main = nil
        service = nil
        try await super.tearDown()
    }

    // Setup

    private func node(_ id: String, _ browseName: String, _ cls: EditableNodeClass,
                      parent: String = "", references: [EditableReference] = []) -> EditableNode {
        let node = EditableNode(nodeId: id, browseName: browseName,
                                displayName: SimModelPlanner.localName(browseName), nodeClass: cls)
        node.parentNodeId = parent
        node.references = references
        return node
    }

    /// Objects ▸ Device ▸ {Speed (ns=2), Reset(), Section ▸ Inner ▸ Deep}.
    private func makeModel() -> EditableNodeSet {
        let set = EditableNodeSet(name: "BrowserModel", namespaceUri: Self.nsA)
        set.addNamespace(Self.nsB)
        set.addNode(node("ns=1;i=1000", "1:Device", .object, references: [
            EditableReference(referenceType: "Organizes", isForward: false, targetNodeId: "i=85"),
            EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=58")
        ]))
        let speedNode = node("ns=2;i=2000", "2:Speed", .variable, parent: "ns=1;i=1000", references: [
            EditableReference(referenceType: "HasComponent", isForward: false, targetNodeId: "ns=1;i=1000")
        ])
        speedNode.dataType = "Double"
        speedNode.value = "5.5"
        speedNode.accessLevel = 3
        set.addNode(speedNode)

        let resetNode = node("ns=1;i=1005", "1:Reset", .method, parent: "ns=1;i=1000")
        resetNode.inputArguments = [EditableArgument(name: "Level", dataType: "Int32", valueRank: -1)]
        set.addNode(resetNode)

        set.addNode(node("ns=1;i=1100", "1:Section", .object, parent: "ns=1;i=1000"))
        set.addNode(node("ns=1;i=1101", "1:Inner", .object, parent: "ns=1;i=1100"))
        let deepNode = node("ns=1;i=1102", "1:Deep", .variable, parent: "ns=1;i=1101")
        deepNode.dataType = "Int32"
        deepNode.value = "7"
        set.addNode(deepNode)
        return set
    }

    private func connectedViewModel() async throws -> MainViewModel {
        let service = SimulationServerService(defaults: isolatedDefaults(), persistsSecrets: false)
        service.port = TestEnvironment.freePort()
        service.simulateValues = false
        self.service = service
        let loaded = await service.load(makeModel(), source: .editor, name: "BrowserModel")
        XCTAssertTrue(loaded)
        await service.start()
        XCTAssertTrue(service.isRunning, service.lastError ?? "")

        let main = TestEnvironment.mainViewModel()
        self.main = main
        var config = OPCUAClientConfiguration()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        try await main.opcuaService.connect(to: service.endpointURL, configuration: config)
        await main.browseVM.loadRootNodes()
        return main
    }

    // Tests

    func test_navigateByNodeId_placesNodeInTree_andMethodStateFollowsSelection() async throws {
        let main = try await connectedViewModel()
        XCTAssertTrue(main.rootNodes.contains { $0.nodeId == device })
        XCTAssertNil(main.browseVM.findNode(withId: deep), "Not loaded yet")

        // Deep node: path resolved by inverse browses and loaded level by level.
        let reached = await main.browseVM.navigateToNode(deep)
        XCTAssertTrue(reached)
        let selected = try XCTUnwrap(main.selectedNode)
        XCTAssertEqual(selected.nodeId, deep)
        XCTAssertEqual(selected.path.map(\.nodeId).suffix(4),
                       [device, OPCUANodeId(namespaceIndex: 1, numericId: 1100),
                        OPCUANodeId(namespaceIndex: 1, numericId: 1101), deep])
        XCTAssertFalse(main.browseVM.isDetached(selected))
        XCTAssertTrue(selected.parent?.isExpanded == true)

        // Method by NodeId: its object is found, the arguments load.
        let methodReached = await main.browseVM.navigateToNode(reset)
        XCTAssertTrue(methodReached)
        XCTAssertEqual(main.selectedMethod?.methodId, reset)
        XCTAssertEqual(main.selectedMethod?.objectId, device)
        XCTAssertNotNil(main.methodVM.methodForSelection)

        // Another node: the method (and value/attributes) of A never stay.
        let speedNode = try XCTUnwrap(main.browseVM.findNode(withId: speed))
        await main.browseVM.selectNode(speedNode)
        XCTAssertNil(main.selectedMethod)
        XCTAssertNil(main.methodVM.methodForSelection)
        XCTAssertEqual(main.selectedNodeInfo?.nodeId, speed)
        XCTAssertEqual(main.selectedNodeValue?.value.value as? Double, 5.5)

        // A method node without a tree parent: no stale method from before.
        let methodB = BrowseTreeNode(nodeId: OPCUANodeId(namespaceIndex: 1, numericId: 99_999), browseName: "1:B",
                                     displayName: "B", nodeClass: .method)
        await main.browseVM.navigateToNode(reset)
        XCTAssertNotNil(main.selectedMethod)
        await main.browseVM.selectNode(methodB)
        XCTAssertNil(main.selectedMethod, "Method A must not survive the selection of method B")
        XCTAssertNil(main.methodVM.methodForSelection)
        main.dismissError()
    }

    func test_unknownNodeId_returnsFalse() async throws {
        let main = try await connectedViewModel()
        let before = main.selectedNode
        let reached = await main.browseVM.navigateToNode(OPCUANodeId(namespaceIndex: 1, numericId: 424_242))
        XCTAssertFalse(reached)
        XCTAssertTrue(main.selectedNode === before)
    }

    func test_refresh_keepsExpansionSelectionAndIdentity() async throws {
        let main = try await connectedViewModel()
        await main.browseVM.navigateToNode(speed)
        let deviceNode = try XCTUnwrap(main.rootNodes.first { $0.nodeId == device })
        let speedNode = try XCTUnwrap(main.selectedNode)
        XCTAssertTrue(deviceNode.isExpanded)
        let historyCount = main.browseHistory.count

        await main.browseVM.refreshTree()

        XCTAssertTrue(main.rootNodes.first { $0.nodeId == device } === deviceNode)
        XCTAssertTrue(deviceNode.isExpanded && deviceNode.isLoaded)
        XCTAssertTrue(deviceNode.children.contains { $0 === speedNode })
        XCTAssertTrue(main.selectedNode === speedNode)
        XCTAssertEqual(main.browseHistory.count, historyCount)
    }

    func test_expandToLevel_loadsMissingLevels() async throws {
        let main = try await connectedViewModel()
        let deviceNode = try XCTUnwrap(main.rootNodes.first { $0.nodeId == device })
        XCTAssertFalse(deviceNode.isLoaded)

        main.browseVM.expand([deviceNode], toLevel: 3)
        await main.browseVM.waitForExpansion()

        XCTAssertTrue(deviceNode.isExpanded && deviceNode.isLoaded)
        let section = try XCTUnwrap(deviceNode.children.first { $0.displayName == "Section" })
        XCTAssertTrue(section.isExpanded && section.isLoaded)
        let inner = try XCTUnwrap(section.children.first { $0.displayName == "Inner" })
        XCTAssertTrue(inner.isLoaded, "Level 3 is loaded and expanded")
        XCTAssertTrue(inner.children.contains { $0.nodeId == deep })
        XCTAssertNil(main.browseVM.expansion, "Finished without hitting the limit")

        main.browseVM.expand([deviceNode], toLevel: 1)
        await main.browseVM.waitForExpansion()
        XCTAssertFalse(section.isExpanded, "Deeper levels collapse")
    }

    func test_browsePath_resolvesAndNavigates() async throws {
        let main = try await connectedViewModel()
        let target = try await main.browseVM.resolveBrowsePath("/Objects/1:Device/2:Speed")
        XCTAssertEqual(target.nodeId, speed)
        XCTAssertEqual(target.path, [.objects, device])

        let relative = try await main.browseVM.resolveBrowsePath("Device/Section/Inner/Deep")
        XCTAssertEqual(relative.nodeId, deep)

        do {
            _ = try await main.browseVM.resolveBrowsePath("/Objects/Device/Missing")
            XCTFail("Unknown segment must fail")
        } catch {}

        let reached = await main.browseVM.navigateToNode(target.nodeId, knownPath: target.path)
        XCTAssertTrue(reached)
        XCTAssertEqual(main.selectedNode?.parent?.nodeId, device)
    }

    func test_serverSearch_findsNodesOutsideTheLoadedTree() async throws {
        let main = try await connectedViewModel()
        XCTAssertTrue(NodeSearchMatcher.treeHits(in: main.rootNodes, query: "deep", classes: nil, limit: 10).isEmpty)

        main.browseVM.startServerSearchIndex()
        let index = main.browseVM.searchIndex
        for _ in 0..<200 where index.isRunning {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(index.isComplete)
        let hit = try XCTUnwrap(index.hits(for: "deep", classes: [.variable], limit: 10).first)
        XCTAssertEqual(hit.nodeId, deep)
        XCTAssertEqual(hit.pathNames.suffix(3), ["Device", "Section", "Inner"])
        XCTAssertTrue(index.hits(for: "deep", classes: [.method], limit: 10).isEmpty)

        let opened = await main.browseVM.open(hit)
        XCTAssertTrue(opened)
        XCTAssertEqual(main.selectedNode?.nodeId, deep)
        XCTAssertFalse(main.browseVM.isDetached(try XCTUnwrap(main.selectedNode)))
    }

    /// A reveal still running when the connection is reset neither selects
    /// anything nor rebuilds the cleared tree.
    func test_resetForNewSession_stopsRunningReveal() async throws {
        let main = try await connectedViewModel()
        XCTAssertNil(main.selectedNode)
        let reveal = Task { await main.browseVM.navigateToNode(deep) }
        for _ in 0..<1_000 where !main.browseVM.isRevealing { await Task.yield() }
        XCTAssertTrue(main.browseVM.isRevealing)

        // What a disconnect does: reset the browser, clear the tree.
        main.browseVM.resetForNewSession()
        main.rootNodes = []
        let reached = await reveal.value

        XCTAssertFalse(reached)
        XCTAssertNil(main.selectedNode)
        XCTAssertTrue(main.rootNodes.isEmpty, "No browse into a cleared tree")
        XCTAssertFalse(main.browseVM.isRevealing)
        XCTAssertNil(main.browseVM.expansion)
        XCTAssertEqual(main.browseVM.loadedNodeCount, 0)
    }

    /// Fast selections: only the last node's details are shown.
    func test_rapidSelection_showsOnlyTheLastNode() async throws {
        let main = try await connectedViewModel()
        await main.browseVM.navigateToNode(speed)
        let speedNode = try XCTUnwrap(main.selectedNode)
        let deviceNode = try XCTUnwrap(main.browseVM.findNode(withId: device))

        let first = Task { await main.browseVM.selectNode(deviceNode) }
        let second = Task { await main.browseVM.selectNode(speedNode) }
        await first.value
        await second.value

        XCTAssertTrue(main.selectedNode === speedNode)
        XCTAssertEqual(main.selectedNodeInfo?.nodeId, speed)
        XCTAssertEqual(main.selectedNodeValue?.value.value as? Double, 5.5)
        XCTAssertFalse(main.browseVM.isLoadingDetails(for: speedNode))
        XCTAssertFalse(main.browseVM.isLoadingDetails(for: deviceNode))
    }

    /// A failed attribute read is reported for the node (retry instead of a
    /// spinner) and cleared by the next selection.
    func test_failedInfoRead_isRecordedAndCleared() async throws {
        let main = try await connectedViewModel()
        let deviceNode = try XCTUnwrap(main.rootNodes.first { $0.nodeId == device })
        await main.opcuaService.disconnect()

        await main.browseVM.selectNode(deviceNode)
        XCTAssertNil(main.selectedNodeInfoIfCurrent)
        XCTAssertNotNil(main.browseVM.infoLoadError(for: deviceNode))
        XCTAssertFalse(main.browseVM.isLoadingDetails(for: deviceNode))
        main.dismissError()

        let other = BrowseTreeNode(nodeId: speed, browseName: "2:Speed", displayName: "Speed", nodeClass: .variable)
        await main.browseVM.selectNode(other)
        XCTAssertNil(main.browseVM.infoLoadError(for: deviceNode))
        main.dismissError()
    }

    /// A browse clears row errors only when there are some, so the rows
    /// (which all read loadErrors) are not invalidated by every load.
    func test_browse_doesNotInvalidateRowErrors() async throws {
        let main = try await connectedViewModel()
        let deviceNode = try XCTUnwrap(main.rootNodes.first { $0.nodeId == device })
        let objects = try XCTUnwrap(main.rootNodes.first { $0.nodeId == .objects })
        let changed = ChangeFlag()
        withObservationTracking {
            _ = main.browseVM.loadError(for: objects)
        } onChange: {
            changed.set()
        }
        await main.browseVM.loadExpandedRow(deviceNode)
        XCTAssertTrue(deviceNode.isLoaded)
        XCTAssertFalse(changed.isSet)

        // Loaded and expanded: loading the row again never collapses it.
        deviceNode.isExpanded = true
        await main.browseVM.loadExpandedRow(deviceNode)
        XCTAssertTrue(deviceNode.isExpanded)

        main.browseVM.recountLoadedNodes()
        XCTAssertEqual(main.browseVM.loadedNodeCount, BrowserTree.loadedCount(in: main.rootNodes))
    }

    /// The loaded-node count follows browses on its own (throttled).
    func test_loadedNodeCount_followsBrowses() async throws {
        let main = try await connectedViewModel()
        let deviceNode = try XCTUnwrap(main.rootNodes.first { $0.nodeId == device })
        await main.browseVM.loadChildren(of: deviceNode)
        try await Task.sleep(for: BrowseViewModel.recountInterval * 3)
        XCTAssertEqual(main.browseVM.loadedNodeCount, BrowserTree.loadedCount(in: main.rootNodes))
        XCTAssertGreaterThan(main.browseVM.loadedNodeCount, main.rootNodes.count)
    }

    /// `ns:Name` runs resolve through TranslateBrowsePaths; a first segment
    /// below Objects and misses behave as with browsing.
    func test_browsePath_prefixedSegmentsUseTranslate() async throws {
        let main = try await connectedViewModel()
        let section = OPCUANodeId(namespaceIndex: 1, numericId: 1100)
        let inner = OPCUANodeId(namespaceIndex: 1, numericId: 1101)

        main.browseVM.pathResolutionCounts = .init()
        let full = try await main.browseVM.resolveBrowsePath("/0:Objects/1:Device/1:Section/1:Inner/1:Deep")
        XCTAssertEqual(full.nodeId, deep)
        XCTAssertEqual(full.path, [.objects, device, section, inner])
        XCTAssertEqual(main.browseVM.pathResolutionCounts, .init(translates: 1, browses: 0),
                       "One TranslateBrowsePaths request, no browse fallback")

        // Not below Root: resolved from Objects, which joins the path.
        let fromObjects = try await main.browseVM.resolveBrowsePath("1:Device/1:Section")
        XCTAssertEqual(fromObjects.nodeId, section)
        XCTAssertEqual(fromObjects.path, [.objects, device])

        // Mixed: browse, translate run, browse, translate run.
        main.browseVM.pathResolutionCounts = .init()
        let mixed = try await main.browseVM.resolveBrowsePath("/Objects/1:Device/1:Section/Inner/1:Deep")
        XCTAssertEqual(mixed.nodeId, deep)
        XCTAssertEqual(mixed.path, [.objects, device, section, inner])
        XCTAssertEqual(main.browseVM.pathResolutionCounts, .init(translates: 2, browses: 2))

        do {
            _ = try await main.browseVM.resolveBrowsePath("/0:Objects/1:Device/1:Nope")
            XCTFail("Unknown segment must fail")
        } catch {
            XCTAssertTrue(OPCUAError.describe(error).contains("1:Nope"), OPCUAError.describe(error))
        }
        do {
            _ = try await main.browseVM.resolveBrowsePath("/Objects/2:Device")
            XCTFail("Wrong namespace must fail")
        } catch {}
    }

    /// A model change marks the crawl outdated but keeps it searchable; the
    /// next search rebuilds it in the background after a quiet period and
    /// swaps the entries in. Rebuilds are spaced; a new session discards.
    func test_searchIndex_rebuildsAfterModelChange() async throws {
        let main = try await connectedViewModel()
        let index = main.browseVM.searchIndex
        XCTAssertFalse(main.browseVM.rebuildServerSearchIndexIfNeeded(), "Nothing to rebuild yet")

        main.browseVM.startServerSearchIndex()
        for _ in 0..<200 where index.isRunning {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(index.isComplete)
        let invalidation = index.invalidation
        let entryCount = index.entries.count

        // Short waits for the test; the order matters, not the length.
        index.quietPeriod = .milliseconds(300)
        index.minimumRebuildInterval = .milliseconds(300)

        // The core's model-change signal resets the index (MainViewModel).
        main.opcuaService.noteAddressSpaceChanged()
        for _ in 0..<100 where !index.needsRebuild {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(index.needsRebuild)
        XCTAssertTrue(index.isOutdated)
        XCTAssertGreaterThan(index.invalidation, invalidation)
        XCTAssertEqual(index.entries.count, entryCount, "Old entries stay searchable")
        XCTAssertTrue(index.isComplete)

        // Requested at once, but started only after the quiet period.
        XCTAssertTrue(main.browseVM.rebuildServerSearchIndexIfNeeded())
        XCTAssertFalse(index.isRunning)
        XCTAssertTrue(index.needsRebuild)
        for _ in 0..<100 where index.needsRebuild {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(index.needsRebuild, "The waiting rebuild started")
        if index.isRunning {
            XCTAssertTrue(index.isRebuilding)
            XCTAssertTrue(index.hasResults, "Searchable while rebuilding")
        }
        for _ in 0..<200 where index.isRunning {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(index.isComplete)
        XCTAssertFalse(index.isOutdated)
        XCTAssertFalse(index.isRebuilding)
        XCTAssertEqual(index.hits(for: "deep", classes: [.variable], limit: 10).first?.nodeId, deep)

        // Frequent changes: at most one automatic crawl per interval.
        index.minimumRebuildInterval = .seconds(60)
        index.quietPeriod = .zero
        index.reset()
        XCTAssertTrue(main.browseVM.rebuildServerSearchIndexIfNeeded())
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(index.isRunning, "Spaced from the last crawl")
        XCTAssertTrue(index.isOutdated)
        XCTAssertTrue(index.hasResults)
        // Rescan by hand runs at once.
        main.browseVM.startServerSearchIndex(force: true)
        XCTAssertTrue(index.isRebuilding)
        XCTAssertTrue(index.hasResults)
        for _ in 0..<200 where index.isRunning {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(index.isOutdated)
        XCTAssertFalse(index.needsRebuild)

        // A new session: dropped for good.
        main.browseVM.resetForNewSession()
        XCTAssertFalse(index.needsRebuild)
        XCTAssertFalse(index.hasResults)
        // A reset of an empty index has nothing to rebuild.
        index.reset()
        XCTAssertFalse(index.needsRebuild)
    }

    /// Method calls report the method status; read-only connections refuse
    /// them before anything is sent.
    func test_methodCall_detailedStatusAndReadOnly() async throws {
        let main = try await connectedViewModel()
        await main.browseVM.navigateToNode(reset)
        let method = try XCTUnwrap(main.methodVM.methodForSelection)
        let session = MethodCallSession(postsToasts: false)
        session.setValues([.int32(3)], for: method)

        main.isReadOnly = true
        let refused = await session.call(method, service: main.opcuaService)
        XCTAssertFalse(refused)
        let refusedOutcome = try XCTUnwrap(session.outcome(for: method))
        XCTAssertEqual(refusedOutcome.errorMessage, OPCUAError.readOnly.localizedDescription)
        XCTAssertNil(refusedOutcome.status)

        main.isReadOnly = false
        await session.call(method, service: main.opcuaService)
        let outcome = try XCTUnwrap(session.outcome(for: method))
        XCTAssertTrue(outcome.succeeded, outcome.errorMessage ?? "")
        XCTAssertNotNil(outcome.status, "A returned call carries its status")
        XCTAssertEqual(session.history.first?.status?.code, outcome.status?.code)

        let notes = MethodCallSession.argumentNotes(
            [OPCUAStatusCode(code: 0), OPCUAStatusCode(code: 0x00A0_0000), OPCUAStatusCode(code: 0x8074_0000)],
            arguments: method.inputArguments)
        XCTAssertEqual(notes.map(\.index), [1, 2])
        XCTAssertEqual(notes.first?.name, String(localized: "Argument 2"))
        let named = MethodCallSession.argumentNotes([OPCUAStatusCode(code: 0x4000_0000)], arguments: method.inputArguments)
        XCTAssertEqual(named.first?.name, "Level")
    }
}

/// Set from an observation callback (which may run on any thread).
private final class ChangeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
