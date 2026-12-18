//
//  BrowseViewModel.swift
//  OPC_player
//
//  Handles node browsing, navigation history, and recent nodes
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Observation
import SwiftUI
import os.log

private let logger = Logger(subsystem: "com.LucasAapps.iOPCPlayer", category: "Browse")

@MainActor
@Observable
final class BrowseViewModel {
    @ObservationIgnored unowned let main: MainViewModel

    /// Upper bound for the Back/Forward history.
    nonisolated static let maxHistoryCount = 100
    /// Upper bound for the recent-nodes menu.
    nonisolated static let maxRecentCount = 20
    /// Bounds for "Expand to Level" / "Expand All" so a large server stays usable.
    nonisolated static let expansionNodeLimit = 2_000
    nonisolated static let expansionParallelism = 4
    /// Deepest inverse walk when looking for a node's place in the tree.
    nonisolated static let maxPathDepth = 32
    /// Selections closer together than this are debounced (arrow keys, fast clicks).
    nonisolated static let rapidSelectionWindow: Duration = .milliseconds(300)
    nonisolated static let detailDebounce: Duration = .milliseconds(150)

    /// Browse failures per tree row (shown inline with a retry button).
    private(set) var loadErrors: [BrowseTreeNode.ID: String] = [:]

    /// Running "Expand to Level" / "Expand All" job.
    struct ExpansionProgress: Equatable {
        var loadedNodes = 0
        var limit: Int
        var wasTruncated = false
        var isRunning = true
    }
    private(set) var expansion: ExpansionProgress?

    /// True while a node reached by NodeId is placed into the tree.
    private(set) var isRevealing = false

    /// Last failed attribute read of a selected node (detail panes show it
    /// with a retry instead of an endless spinner).
    private(set) var infoLoadFailure: (nodeId: OPCUANodeId, message: String)?
    /// Node whose details (attributes, then references) are being read.
    private(set) var detailsLoadingNodeId: OPCUANodeId?

    /// Loaded tree rows, recounted at most every `recountInterval` (the
    /// footer, tree filter and search status read it instead of walking
    /// the whole tree on every render).
    private(set) var loadedNodeCount = 0
    /// Changes when the loaded tree changed (throttled like the count).
    private(set) var treeRevision = 0
    nonisolated static let recountInterval: Duration = .milliseconds(250)

    /// Server-wide search index of this connection (⌘F and the browser search).
    let searchIndex = AddressSpaceIndex()

    /// Requests sent by BrowsePath resolutions (`resolveBrowsePath`), so
    /// tests can tell TranslateBrowsePaths from the browse fallback.
    struct PathResolutionCounts: Equatable {
        var translates = 0
        var browses = 0
    }
    @ObservationIgnored var pathResolutionCounts = PathResolutionCounts()

    // Load generations: only the most recent load owns the spinner flag, so a
    // superseded (stale) load can't hide the spinner of the current one.
    @ObservationIgnored private var infoLoadGeneration = 0
    @ObservationIgnored private var referencesLoadGeneration = 0
    /// One browse per node; concurrent requests (refresh while loading,
    /// collapse/expand) share it instead of sending a second request.
    @ObservationIgnored private var loadTasks: [BrowseTreeNode.ID: Task<Bool, Never>] = [:]
    /// Detail reads of the current selection; replaced (and cancelled) per selection.
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    @ObservationIgnored private var lastSelectionAt: ContinuousClock.Instant?
    @ObservationIgnored private var expansionTask: Task<Void, Never>?
    @ObservationIgnored private var recountTask: Task<Void, Never>?
    /// Bumped per connection; reveals and expansions started in an earlier
    /// session stop at their next await.
    @ObservationIgnored private(set) var sessionGeneration = 0

    init(main: MainViewModel) {
        self.main = main
    }

    // Tree loading

    /// Loads the root level. With a tree on screen this is a refresh that
    /// keeps expansion, selection and history (see `refreshTree`).
    func loadRootNodes() async {
        if main.rootNodes.isEmpty {
            await reloadRoots()
        } else {
            await refreshTree()
        }
    }

    /// Re-reads the roots and every expanded, loaded subtree and merges the
    /// result into the existing nodes (by NodeId), so expansion, selection
    /// and Back/Forward stay intact.
    func refreshTree() async {
        guard await reloadRoots() else { return }
        await refreshLoadedChildren(of: main.rootNodes)
        rebindReferences()
    }

    /// Re-reads one subtree (context menu "Refresh").
    func refresh(_ node: BrowseTreeNode) async {
        node.isLoaded = false
        guard await loadChildren(of: node) else { return }
        await refreshLoadedChildren(of: node.children)
        rebindReferences()
    }

    @discardableResult
    private func reloadRoots() async -> Bool {
        main.isLoading = true
        defer { main.isLoading = false }
        do {
            let references = try await main.opcuaService.browseRootNodes()
            let standardFolders = [
                BrowseTreeNode(nodeId: .objects, browseName: "Objects", displayName: "Objects", nodeClass: .object),
                BrowseTreeNode(nodeId: .types, browseName: "Types", displayName: "Types", nodeClass: .object),
                BrowseTreeNode(nodeId: .views, browseName: "Views", displayName: "Views", nodeClass: .view),
            ]
            let previous = main.rootNodes
            var roots = Self.merge(references, into: previous, parent: nil)
            for folder in standardFolders where !roots.contains(where: { $0.nodeId == folder.nodeId }) {
                // Keep the existing folder node (expansion, children) when there is one.
                roots.append(previous.last { $0.nodeId == folder.nodeId } ?? folder)
            }
            main.rootNodes = roots
            noteTreeChanged()
            return true
        } catch {
            main.presentError(error.localizedDescription)
            return false
        }
    }

    /// Expanded children are re-read, collapsed ones are only marked stale
    /// (they reload on the next expand and keep their rows meanwhile).
    private func refreshLoadedChildren(of nodes: [BrowseTreeNode]) async {
        for node in nodes where node.isLoaded {
            if Task.isCancelled { return }
            node.isLoaded = false
            guard node.isExpanded else { continue }
            if await loadChildren(of: node) {
                await refreshLoadedChildren(of: node.children)
            }
        }
    }

    /// New child list from `references`, reusing existing nodes with the same
    /// NodeId (their expansion, loaded children and identity stay). Duplicate
    /// targets (one node reached by two references) appear once.
    static func merge(_ references: [OPCUAReferenceDescription], into existing: [BrowseTreeNode],
                      parent: BrowseTreeNode?) -> [BrowseTreeNode] {
        merge(fresh: references.map(BrowseTreeNode.init(from:)), into: existing, parent: parent)
    }

    /// `merge` for freshly built nodes (one per reference, in server order).
    static func merge(fresh incoming: [BrowseTreeNode], into existing: [BrowseTreeNode],
                      parent: BrowseTreeNode?) -> [BrowseTreeNode] {
        var byId: [OPCUANodeId: BrowseTreeNode] = [:]
        for node in existing where byId[node.nodeId] == nil { byId[node.nodeId] = node }
        var seen = Set<OPCUANodeId>()
        var result: [BrowseTreeNode] = []
        result.reserveCapacity(incoming.count)
        for fresh in incoming where seen.insert(fresh.nodeId).inserted {
            if let old = byId[fresh.nodeId], old.browseName == fresh.browseName,
               old.displayName == fresh.displayName, old.nodeClass == fresh.nodeClass,
               old.typeDefinition == fresh.typeDefinition {
                old.parent = parent
                result.append(old)
                continue
            }
            fresh.parent = parent
            // Renamed or retyped: new attributes, same subtree state.
            if let old = byId[fresh.nodeId] {
                fresh.children = old.children
                for child in fresh.children { child.parent = fresh }
                fresh.isLoaded = old.isLoaded
                fresh.isExpanded = old.isExpanded
            }
            result.append(fresh)
        }
        return result
    }

    /// Expands `node`, loading its children first if needed. A loaded node
    /// toggles (existing callers rely on that).
    func expandNode(_ node: BrowseTreeNode) async {
        guard !node.isLoaded else {
            node.isExpanded.toggle()
            return
        }
        node.isExpanded = true
        if await loadChildren(of: node), node.isExpanded {
            let count = node.children.count
            AccessibilityNotification.Announcement(
                String(localized: "\(node.displayName): \(count) child nodes loaded")).post()
        }
    }

    /// Loads the children of `node` once; a running browse is awaited, not
    /// repeated. Expansion is left as the user set it meanwhile (collapsing
    /// during a slow browse stays collapsed). False on failure: the row then
    /// shows the error with a retry button and is collapsed.
    @discardableResult
    func loadChildren(of node: BrowseTreeNode) async -> Bool {
        if node.isLoaded { return true }
        if let running = loadTasks[node.id] { return await running.value }
        let task = Task { await self.performLoad(node) }
        loadTasks[node.id] = task
        let succeeded = await task.value
        loadTasks[node.id] = nil
        return succeeded
    }

    private func performLoad(_ node: BrowseTreeNode) async -> Bool {
        node.isLoading = true
        // Every row reads loadErrors: write only when there is something to clear.
        clearLoadError(node)
        let session = sessionGeneration
        defer { node.isLoading = false }
        do {
            let references = try await main.opcuaService.browseChildren(of: node.nodeId)
            node.children = Self.merge(references, into: node.children, parent: node)
            node.isLoaded = true
            noteTreeChanged()
            return true
        } catch {
            logger.error("Browse failed for \(node.nodeId.toString(), privacy: .public): \(error.localizedDescription, privacy: .public)")
            node.isExpanded = false
            // Rows of an earlier connection are gone; don't keep their errors.
            if session == sessionGeneration { loadErrors[node.id] = error.localizedDescription }
            return false
        }
    }

    /// Retry after a failed browse (row button).
    func retryLoad(_ node: BrowseTreeNode) async {
        clearLoadError(node)
        node.isExpanded = true
        await loadChildren(of: node)
    }

    func loadError(for node: BrowseTreeNode) -> String? {
        loadErrors[node.id]
    }

    private func clearLoadError(_ node: BrowseTreeNode) {
        if loadErrors[node.id] != nil { loadErrors[node.id] = nil }
    }

    /// Loads the children of a row the user just expanded. Unlike
    /// `expandNode` it never toggles, so a browse finishing meanwhile (expand
    /// to level, reveal, refresh) can't collapse the row again.
    func loadExpandedRow(_ node: BrowseTreeNode) async {
        guard !node.isLoaded else { return }
        if await loadChildren(of: node), node.isExpanded {
            let count = node.children.count
            AccessibilityNotification.Announcement(
                String(localized: "\(node.displayName): \(count) child nodes loaded")).post()
        }
    }

    // Loaded node count

    /// Schedules a recount; at most one walk per `recountInterval`, however
    /// many browses finish meanwhile.
    private func noteTreeChanged() {
        guard recountTask == nil else { return }
        recountTask = Task { [weak self] in
            try? await Task.sleep(for: Self.recountInterval)
            guard let self, !Task.isCancelled else { return }
            self.recountTask = nil
            self.recountLoadedNodes()
        }
    }

    /// Counts the loaded rows now (also used by tests).
    func recountLoadedNodes() {
        let count = BrowserTree.loadedCount(in: main.rootNodes)
        if count != loadedNodeCount { loadedNodeCount = count }
        treeRevision &+= 1
    }

    // Session

    /// Drops every per-connection job and state: running browses, the
    /// detail read, expansions, reveals, row errors and the search index.
    /// Call when the tree is cleared for a disconnect or a new connection.
    func resetForNewSession() {
        sessionGeneration &+= 1
        expansionTask?.cancel()
        expansionTask = nil
        expansion = nil
        detailTask?.cancel()
        detailTask = nil
        detailsLoadingNodeId = nil
        lastSelectionAt = nil
        for task in loadTasks.values { task.cancel() }
        loadTasks = [:]
        if !loadErrors.isEmpty { loadErrors = [:] }
        isRevealing = false
        infoLoadFailure = nil
        recountTask?.cancel()
        recountTask = nil
        loadedNodeCount = 0
        treeRevision &+= 1
        searchIndex.discard()
    }

    // Expand to level

    /// Expands `roots` down to `level` (1 = the roots themselves), loading
    /// missing levels with a few browses in parallel. Nil = everything, up
    /// to the node limit. Deeper loaded levels are collapsed.
    func expand(_ roots: [BrowseTreeNode], toLevel level: Int?, limit: Int = BrowseViewModel.expansionNodeLimit) {
        cancelExpansion()
        expansion = ExpansionProgress(limit: limit)
        expansionTask = Task {
            await runExpansion(roots, level: level, limit: limit)
            guard !Task.isCancelled else { return }
            // Keep the "limit reached" note visible; clear a plain finish.
            if expansion?.wasTruncated == true {
                expansion?.isRunning = false
            } else {
                expansion = nil
            }
        }
    }

    /// Waits for the running expansion (tests).
    func waitForExpansion() async {
        await expansionTask?.value
    }

    func cancelExpansion() {
        expansionTask?.cancel()
        expansionTask = nil
        expansion = nil
    }

    func dismissExpansionNote() {
        if expansion?.isRunning == false { expansion = nil }
    }

    private func runExpansion(_ roots: [BrowseTreeNode], level: Int?, limit: Int) async {
        let session = sessionGeneration
        var frontier: [(node: BrowseTreeNode, depth: Int)] = roots.map { ($0, 1) }
        var loadedCount = 0
        while !frontier.isEmpty {
            if Task.isCancelled { return }
            let batch = Array(frontier.prefix(Self.expansionParallelism))
            frontier.removeFirst(batch.count)
            var toExpand: [(node: BrowseTreeNode, depth: Int)] = []
            for entry in batch {
                if let level, entry.depth > level {
                    collapse(entry.node)
                } else if Self.isExpandable(entry.node, isStart: entry.depth == 1) {
                    toExpand.append(entry)
                }
            }
            let needLoad = toExpand.filter { !$0.node.isLoaded }.map(\.node)
            if loadedCount + needLoad.count > limit {
                expansion?.wasTruncated = true
                return
            }
            await withTaskGroup(of: Void.self) { group in
                for node in needLoad {
                    group.addTask { _ = await self.loadChildren(of: node) }
                }
            }
            if Task.isCancelled || session != sessionGeneration { return }
            loadedCount += needLoad.count
            expansion?.loadedNodes = loadedCount
            for entry in toExpand where entry.node.isLoaded {
                entry.node.isExpanded = true
                frontier.append(contentsOf: entry.node.children.map { ($0, entry.depth + 1) })
            }
        }
    }

    /// Containers only; the standard Server object (diagnostics) is skipped
    /// unless the expansion starts there.
    private static func isExpandable(_ node: BrowseTreeNode, isStart: Bool) -> Bool {
        if !isStart, node.nodeId == .server { return false }
        switch node.nodeClass {
        case .object, .view, .objectType, .variableType, .dataType, .referenceType: return true
        default: return false
        }
    }

    func collapse(_ node: BrowseTreeNode) {
        var stack = [node]
        while let current = stack.popLast() {
            current.isExpanded = false
            stack.append(contentsOf: current.children)
        }
    }

    // Selection

    func selectNode(_ node: BrowseTreeNode) async {
        let changed = main.selectedNode?.nodeId != node.nodeId
        main.selectedNode = node
        if changed { clearNodeState() }
        recordInHistory(node)
        addToRecentNodes(node)
        await loadDetails(for: node)
    }

    /// Per-node state of the previous selection must never show (or be
    /// written, or called) under the new one.
    private func clearNodeState() {
        main.selectedNodeInfo = nil
        main.currentNodeValue = nil
        main.selectedMethod = nil
        main.nodeReferences = []
        main.methodVM.resetLoadState()
        infoLoadFailure = nil
    }

    /// Append `node` to the history, dropping any forward entries first. The
    /// current index is clamped, so an out-of-range `historyIndex` (e.g. set
    /// externally) can never produce a negative prefix.
    private func recordInHistory(_ node: BrowseTreeNode) {
        if !main.browseHistory.isEmpty {
            let lastIndex = main.browseHistory.count - 1
            let current = min(max(main.historyIndex, 0), lastIndex)
            if current < lastIndex {
                main.browseHistory = Array(main.browseHistory.prefix(current + 1))
            }
        }

        if main.browseHistory.last?.nodeId != node.nodeId {
            main.browseHistory.append(node)
            let overflow = main.browseHistory.count - Self.maxHistoryCount
            if overflow > 0 {
                main.browseHistory.removeFirst(overflow)
            }
        }
        main.historyIndex = main.browseHistory.count - 1
    }

    /// True while `node` is still the selected node (identity, not NodeId, so
    /// a re-created node for the same NodeId counts as a new selection).
    private func isCurrent(_ node: BrowseTreeNode) -> Bool {
        main.selectedNode === node
    }

    /// Loads attributes, then references, for `node` in one task that the
    /// next selection cancels. Rapid selections (arrow keys, fast clicks)
    /// wait briefly first, so only the node the user stops on is read.
    private func loadDetails(for node: BrowseTreeNode) async {
        detailTask?.cancel()
        let now = ContinuousClock.now
        let isRapid = lastSelectionAt.map { $0.duration(to: now) < Self.rapidSelectionWindow } ?? false
        lastSelectionAt = now
        detailsLoadingNodeId = node.nodeId
        let task = Task {
            defer {
                // A newer selection owns the flag once it started.
                if !Task.isCancelled, self.detailsLoadingNodeId == node.nodeId { self.detailsLoadingNodeId = nil }
            }
            if isRapid {
                try? await Task.sleep(for: Self.detailDebounce)
            }
            guard !Task.isCancelled, self.isCurrent(node) else { return }
            await self.loadNodeInfo(for: node)
            guard !Task.isCancelled, self.isCurrent(node) else { return }
            await self.loadNodeReferences(for: node)
        }
        detailTask = task
        await task.value
    }

    func loadNodeInfo(for node: BrowseTreeNode) async {
        infoLoadGeneration &+= 1
        let generation = infoLoadGeneration
        main.isLoading = true
        defer {
            if generation == infoLoadGeneration { main.isLoading = false }
        }

        if infoLoadFailure != nil { infoLoadFailure = nil }
        do {
            let info = try await main.opcuaService.readNodeInfo(of: node.nodeId)
            // Drop the result if the user selected another node meanwhile, or a
            // newer load for this node was started.
            guard !Task.isCancelled, isCurrent(node), generation == infoLoadGeneration else { return }
            main.selectedNodeInfo = info

            if node.nodeClass == .variable {
                await main.refreshCurrentValue()
                guard !Task.isCancelled, isCurrent(node) else { return }
            }

            if node.nodeClass == .method {
                await loadMethodInfo(for: node)
            }
        } catch {
            // An abandoned selection's failure is noise; only report current ones.
            guard !Task.isCancelled, isCurrent(node), generation == infoLoadGeneration else { return }
            // Never leave the previous node's attributes on screen (or feed them
            // into a write) for the newly selected node.
            if main.selectedNodeInfo?.nodeId != node.nodeId {
                main.selectedNodeInfo = nil
            }
            infoLoadFailure = (node.nodeId, error.localizedDescription)
            main.presentError(error.localizedDescription)
        }
    }

    /// Why the attributes of `node` could not be read (nil while loading or
    /// after success).
    func infoLoadError(for node: BrowseTreeNode) -> String? {
        guard let failure = infoLoadFailure, failure.nodeId == node.nodeId else { return nil }
        return failure.message
    }

    /// True while the details of `node` are read (or about to be).
    func isLoadingDetails(for node: BrowseTreeNode) -> Bool {
        detailsLoadingNodeId == node.nodeId
    }

    /// Retry button of the detail panes: re-reads attributes and references.
    func reloadDetails(for node: BrowseTreeNode) async {
        guard isCurrent(node) else { return }
        await loadDetails(for: node)
    }

    /// Reads the method's arguments for the object it belongs to. False
    /// when no owning object was found or the read failed.
    @discardableResult
    func loadMethodInfo(for node: BrowseTreeNode) async -> Bool {
        main.methodVM.noteLoading(methodId: node.nodeId)
        guard let objectId = await methodOwner(of: node) else {
            main.methodVM.noteLoadFailure(methodId: node.nodeId,
                                          message: String(localized: "No parent object found for this method"))
            return false
        }
        return await main.methodVM.loadMethodInfo(methodId: node.nodeId, objectId: objectId)
    }

    /// Object a method is called on: the nearest Object/ObjectType above it
    /// in the tree, else the source of its inverse HasComponent reference
    /// (nodes reached by NodeId have no tree parent).
    func methodOwner(of node: BrowseTreeNode) async -> OPCUANodeId? {
        var current = node.parent
        while let candidate = current {
            if candidate.nodeClass == .object || candidate.nodeClass == .objectType {
                return candidate.nodeId
            }
            current = candidate.parent
        }
        if let owner = try? await main.opcuaService.browse(
            node.nodeId, referenceType: OPCUANodeId(numericId: 47), direction: .inverse, limit: 8
        ).first(where: { $0.nodeClass == .object || $0.nodeClass == .objectType }) {
            return owner.nodeId
        }
        return node.parent?.nodeId
    }

    func loadNodeReferences(for node: BrowseTreeNode) async {
        referencesLoadGeneration &+= 1
        let generation = referencesLoadGeneration
        main.isLoadingReferences = true
        defer {
            if generation == referencesLoadGeneration { main.isLoadingReferences = false }
        }

        do {
            // Every reference type (References, i=31) in both directions.
            let refs = try await main.opcuaService.browseAllReferences(of: node.nodeId)
            guard !Task.isCancelled, isCurrent(node), generation == referencesLoadGeneration else { return }
            main.nodeReferences = refs.map { NodeReference(from: $0) }
        } catch {
            guard !Task.isCancelled, isCurrent(node), generation == referencesLoadGeneration else { return }
            // Don't swallow the failure: log it and notify the user via a
            // discreet Toast (single channel, like ConnectionViewModel). Clear
            // stale references from the previously selected node.
            logger.error("Failed to load node references: \(error.localizedDescription, privacy: .public)")
            ToastManager.postError(String(localized: "toast.referencesFailed"),
                message: error.localizedDescription)
            main.nodeReferences = []
        }
    }

    // Navigation History

    func goBack() async {
        guard main.canGoBack else { return }
        await showHistoryEntry(at: main.historyIndex - 1)
    }

    func goForward() async {
        guard main.canGoForward else { return }
        await showHistoryEntry(at: main.historyIndex + 1)
    }

    /// Jump to the absolute index `index` in `main.browseHistory` (e.g. from
    /// the history menu). The index is clamped to the valid range; the history
    /// itself is neither truncated nor extended (same as Back/Forward).
    func goToHistory(at index: Int) async {
        guard !main.browseHistory.isEmpty else { return }
        let clamped = min(max(index, 0), main.browseHistory.count - 1)
        await showHistoryEntry(at: clamped)
    }

    /// Shared path for Back / Forward / history menu.
    private func showHistoryEntry(at index: Int) async {
        guard main.browseHistory.indices.contains(index) else { return }
        main.historyIndex = index
        let entry = main.browseHistory[index]
        // An entry that left the tree (refresh) shows the tree's node again.
        let node = isInTree(entry) ? entry : (findNode(withId: entry.nodeId) ?? entry)
        if node !== entry { main.browseHistory[index] = node }
        if main.selectedNode?.nodeId != node.nodeId { clearNodeState() }
        main.selectedNode = node
        addToRecentNodes(node)
        await loadDetails(for: node)
    }

    // Navigation by NodeId

    /// Select the node with `nodeId` at its place in the tree: the loaded
    /// tree is used when possible, otherwise the path is resolved by inverse
    /// hierarchical browses (or taken from `knownPath`, anchor first, without
    /// the node itself) and loaded level by level. Without any path the node
    /// is selected detached (the detail pane says so). Returns false when the
    /// node does not exist, could not be read or the user moved on meanwhile.
    @discardableResult
    func navigateToNode(_ nodeId: OPCUANodeId, knownPath: [OPCUANodeId]? = nil) async -> Bool {
        if let node = findNode(withId: nodeId) {
            expandAncestors(of: node)
            await selectNode(node)
            return true
        }

        let selectionAtStart = main.selectedNode
        let session = sessionGeneration
        // The user picked something else, or the connection changed, meanwhile.
        func isStale() -> Bool { main.selectedNode !== selectionAtStart || session != sessionGeneration }
        let notFoundTitle = String(localized: "Node not found: \(nodeId.toString())")
        isRevealing = true
        defer { if session == sessionGeneration { isRevealing = false } }
        do {
            let info = try await main.opcuaService.readNodeInfo(of: nodeId)
            // The user picked something else while we were reading: don't hijack.
            guard !isStale() else { return false }
            // Every existing node has a NodeClass, so Unspecified means "unknown".
            guard info.nodeClass != .unspecified else {
                ToastManager.postError(notFoundTitle)
                return false
            }
            var path = knownPath
            if path == nil {
                path = try? await hierarchicalPath(to: nodeId)
            }
            guard !isStale() else { return false }
            if let path, let node = await expand(along: path + [nodeId], session: session) {
                guard !isStale() else { return false }
                await selectNode(node)
                return true
            }
            guard !isStale() else { return false }
            let node = BrowseTreeNode(
                nodeId: nodeId,
                browseName: info.browseName,
                displayName: info.displayName.isEmpty ? info.browseName : info.displayName,
                nodeClass: info.nodeClass
            )
            await selectNode(node)
            return true
        } catch {
            guard !isStale() else { return false }
            logger.error("navigateToNode failed: \(error.localizedDescription, privacy: .public)")
            ToastManager.postError(notFoundTitle, message: error.localizedDescription)
            return false
        }
    }

    /// Ancestors of `nodeId` from a tree anchor (a loaded node, Objects,
    /// Types or Views) down to its parent, found by inverse hierarchical
    /// browses. Nil when no anchor is reached within the depth limit.
    func hierarchicalPath(to nodeId: OPCUANodeId) async throws -> [OPCUANodeId]? {
        let anchors: Set<OPCUANodeId> = [.root, .objects, .types, .views]
        if anchors.contains(nodeId) { return [] }
        let loaded = loadedNodeIndex()
        var chain: [OPCUANodeId] = []
        var visited: Set<OPCUANodeId> = [nodeId]
        var current = nodeId
        for _ in 0..<Self.maxPathDepth {
            if Task.isCancelled { return nil }
            let parents = try await main.opcuaService.browse(
                current, referenceType: OPCUANodeId(numericId: 33), direction: .inverse, limit: 32)
            let candidates = parents.filter { !visited.contains($0.nodeId) }
            // Prefer a parent already in the tree, then a standard folder.
            guard let parent = candidates.first(where: { loaded[$0.nodeId] != nil })
                    ?? candidates.first(where: { anchors.contains($0.nodeId) })
                    ?? candidates.first else { return nil }
            if parent.nodeId == .root { return chain }
            chain.insert(parent.nodeId, at: 0)
            if loaded[parent.nodeId] != nil || anchors.contains(parent.nodeId) {
                return chain
            }
            visited.insert(parent.nodeId)
            current = parent.nodeId
        }
        return nil
    }

    /// Walks `path` (anchor first, target last) through the tree, loading and
    /// expanding each level; returns the target's tree node.
    func expand(along path: [OPCUANodeId]) async -> BrowseTreeNode? {
        await expand(along: path, session: sessionGeneration)
    }

    /// `expand(along:)` that stops when the connection changed since `session`.
    private func expand(along path: [OPCUANodeId], session: Int) async -> BrowseTreeNode? {
        guard session == sessionGeneration else { return nil }
        if main.rootNodes.isEmpty { await reloadRoots() }
        guard session == sessionGeneration else { return nil }
        let loaded = loadedNodeIndex()
        // Start at the deepest path element that is already in the tree.
        guard let startIndex = path.indices.last(where: { loaded[path[$0]] != nil }),
              var current = loaded[path[startIndex]] else { return nil }
        for nextId in path.dropFirst(startIndex + 1) {
            if Task.isCancelled || session != sessionGeneration { return nil }
            guard await loadChildren(of: current), session == sessionGeneration,
                  let child = current.children.first(where: { $0.nodeId == nextId }) else { return nil }
            current.isExpanded = true
            current = child
        }
        expandAncestors(of: current)
        return current
    }

    /// Expands every ancestor so `node` is visible in the tree.
    func expandAncestors(of node: BrowseTreeNode) {
        var ancestor = node.parent
        while let current = ancestor {
            current.isExpanded = true
            ancestor = current.parent
        }
    }

    /// True when `node` is not part of the tree (reached by NodeId without
    /// a hierarchical path).
    func isDetached(_ node: BrowseTreeNode) -> Bool {
        !isInTree(node)
    }

    // Tree lookups

    /// First loaded node with `nodeId` (roots first, then depth first).
    func findNode(withId nodeId: OPCUANodeId) -> BrowseTreeNode? {
        var stack = Array(main.rootNodes.reversed())
        while let node = stack.popLast() {
            if node.nodeId == nodeId { return node }
            stack.append(contentsOf: node.children.reversed())
        }
        return nil
    }

    /// NodeId → first loaded node, built in one pass.
    private func loadedNodeIndex() -> [OPCUANodeId: BrowseTreeNode] {
        var index: [OPCUANodeId: BrowseTreeNode] = [:]
        var stack = Array(main.rootNodes.reversed())
        while let node = stack.popLast() {
            if index[node.nodeId] == nil { index[node.nodeId] = node }
            stack.append(contentsOf: node.children.reversed())
        }
        return index
    }

    private func isInTree(_ node: BrowseTreeNode) -> Bool {
        var candidate = node
        while let parent = candidate.parent {
            guard parent.children.contains(where: { $0 === candidate }) else { return false }
            candidate = parent
        }
        return main.rootNodes.contains { $0 === candidate }
    }

    /// After a refresh or a delete: History, Recents and the selection point
    /// at tree nodes again (by NodeId); entries whose node left the tree keep
    /// only a detached copy, so they don't hold on to old subtrees.
    func rebindReferences() {
        var members = Set<ObjectIdentifier>()
        var rowIds = Set<BrowseTreeNode.ID>()
        var firstById: [OPCUANodeId: BrowseTreeNode] = [:]
        var stack = Array(main.rootNodes.reversed())
        while let node = stack.popLast() {
            members.insert(ObjectIdentifier(node))
            rowIds.insert(node.id)
            if firstById[node.nodeId] == nil { firstById[node.nodeId] = node }
            stack.append(contentsOf: node.children.reversed())
        }
        var copies: [OPCUANodeId: BrowseTreeNode] = [:]
        func rebind(_ node: BrowseTreeNode) -> BrowseTreeNode {
            if members.contains(ObjectIdentifier(node)) { return node }
            if let inTree = firstById[node.nodeId] { return inTree }
            // Ad-hoc nodes (no parent, no children) are already light.
            if node.parent == nil && node.children.isEmpty { return node }
            if let copy = copies[node.nodeId] { return copy }
            let copy = BrowseTreeNode(nodeId: node.nodeId, browseName: node.browseName,
                                      displayName: node.displayName, nodeClass: node.nodeClass,
                                      typeDefinition: node.typeDefinition)
            copies[node.nodeId] = copy
            return copy
        }
        let history = main.browseHistory.map(rebind)
        if !zip(history, main.browseHistory).allSatisfy({ $0 === $1 }) { main.browseHistory = history }
        let recents = main.recentNodes.map(rebind)
        if !zip(recents, main.recentNodes).allSatisfy({ $0 === $1 }) { main.recentNodes = recents }
        if let selected = main.selectedNode {
            let rebound = rebind(selected)
            if rebound !== selected { main.selectedNode = rebound }
        }
        // Errors of rows that are gone.
        if loadErrors.keys.contains(where: { !rowIds.contains($0) }) {
            loadErrors = loadErrors.filter { rowIds.contains($0.key) }
        }
    }

    // Recent Nodes

    private func addToRecentNodes(_ node: BrowseTreeNode) {
        main.recentNodes.removeAll { $0.nodeId == node.nodeId }
        main.recentNodes.insert(node, at: 0)
        if main.recentNodes.count > Self.maxRecentCount {
            main.recentNodes = Array(main.recentNodes.prefix(Self.maxRecentCount))
        }
    }

    // Remote NodeManagement

    /// Adds an Object or Variable under `parent` on the server and reloads
    /// the parent. Throws so the sheet can stay open and show the error.
    func addRemoteNode(under parent: BrowseTreeNode, isVariable: Bool, requestedId: OPCUANodeId?,
                       browseName: String, namespaceIndex: UInt16, displayName: String,
                       dataType: String) async throws {
        let shownName = displayName.isEmpty ? browseName : displayName
        if isVariable {
            let trimmedType = dataType.trimmingCharacters(in: .whitespaces)
            let dataTypeId = trimmedType.isEmpty ? nil : OPCUANodeId.parse(
                OPCUADataTypeRegistry.resolveToNodeId(trimmedType, aliases: []))
            if !trimmedType.isEmpty && dataTypeId == nil {
                throw OPCUAError.operationFailed(String(localized: "Unknown data type \"\(trimmedType)\"."))
            }
            let value = OPCUADataTypeRegistry.createVariant(from: "", dataType: dataTypeId)
            try await main.opcuaService.addVariableNode(parent: parent.nodeId, requestedId: requestedId,
                browseName: browseName, browseNameNs: namespaceIndex, displayName: shownName,
                dataType: dataTypeId, value: value)
        } else {
            try await main.opcuaService.addObjectNode(parent: parent.nodeId, requestedId: requestedId,
                browseName: browseName, browseNameNs: namespaceIndex, displayName: shownName)
        }
        parent.isExpanded = true
        await refresh(parent)
    }

    /// Deletes a node on the server, reloads its parent and drops the node
    /// from the selection, History, Recents and Favorites.
    func deleteRemoteNode(_ node: BrowseTreeNode) async {
        do {
            try await main.opcuaService.deleteNode(node.nodeId)
        } catch {
            main.presentError(error.localizedDescription)
            return
        }
        forgetNode(node.nodeId)
        if let parent = node.parent {
            await refresh(parent)
        } else {
            await refreshTree()
        }
    }

    /// Drops every reference to a node that no longer exists.
    func forgetNode(_ nodeId: OPCUANodeId) {
        if main.selectedNode?.nodeId == nodeId {
            detailTask?.cancel()
            detailsLoadingNodeId = nil
            main.selectedNode = nil
            clearNodeState()
        }
        let removedBefore = main.browseHistory.prefix(max(main.historyIndex + 1, 0))
            .filter { $0.nodeId == nodeId }.count
        main.browseHistory.removeAll { $0.nodeId == nodeId }
        main.historyIndex = main.browseHistory.isEmpty
            ? -1 : min(max(main.historyIndex - removedBefore, 0), main.browseHistory.count - 1)
        main.recentNodes.removeAll { $0.nodeId == nodeId }
        main.favoritesVM.removeFavorite(nodeId: nodeId)
    }
}
