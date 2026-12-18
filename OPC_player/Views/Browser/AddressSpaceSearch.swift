//
//  AddressSpaceSearch.swift
//  OPC_player
//
//  Server-side node search: a bounded background crawl per connection, the
//  matching over loaded tree and crawl index, and BrowsePath resolution
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Observation

/// A search result, from the loaded tree or from the server crawl.
struct NodeSearchHit: Identifiable, Hashable, Sendable {
    let nodeId: OPCUANodeId
    let displayName: String
    let browseName: String
    let nodeClass: OPCUANodeClass
    /// Display names from the crawl start down to the parent.
    let pathNames: [String]
    /// NodeIds from the crawl start down to the parent (empty when unknown).
    let pathIds: [OPCUANodeId]
    /// Id of the loaded tree row, when the hit came from the tree.
    let treeRowId: BrowseTreeNode.ID?

    var id: String { nodeId.toString() }
    var pathString: String { pathNames.joined(separator: " › ") }

    var draggableInfo: DraggableNodeInfo {
        DraggableNodeInfo(nodeId: nodeId, displayName: displayName, nodeClass: nodeClass)
    }

    @MainActor
    init(node: BrowseTreeNode) {
        nodeId = node.nodeId
        displayName = node.displayName
        browseName = node.browseName
        nodeClass = node.nodeClass
        let ancestors = node.path.dropLast()
        pathNames = ancestors.map(\.displayName)
        pathIds = ancestors.map(\.nodeId)
        treeRowId = node.id
    }

    init(entry: AddressSpaceIndex.Entry, pathNames: [String], pathIds: [OPCUANodeId]) {
        nodeId = entry.nodeId
        displayName = entry.displayName
        browseName = entry.browseName
        nodeClass = entry.nodeClass
        self.pathNames = pathNames
        self.pathIds = pathIds
        treeRowId = nil
    }
}

/// Lower-cased match on DisplayName, BrowseName and NodeId text.
enum NodeSearchMatcher {
    static func key(displayName: String, browseName: String, nodeId: String) -> String {
        "\(displayName)\n\(browseName)\n\(nodeId)".lowercased()
    }

    /// Hits in the loaded tree, deduplicated by NodeId (children of Objects
    /// are also roots, so the same node can be loaded twice).
    @MainActor
    static func treeHits(in roots: [BrowseTreeNode], query: String,
                         classes: Set<OPCUANodeClass>?, limit: Int) -> [NodeSearchHit] {
        let needle = query.lowercased()
        guard !needle.isEmpty else { return [] }
        var seen = Set<OPCUANodeId>()
        var hits: [NodeSearchHit] = []
        var stack = Array(roots.reversed())
        while let node = stack.popLast(), hits.count < limit {
            stack.append(contentsOf: node.children.reversed())
            if let classes, !classes.contains(node.nodeClass) { continue }
            let key = Self.key(displayName: node.displayName, browseName: node.browseName,
                               nodeId: node.nodeId.toString())
            if key.contains(needle), seen.insert(node.nodeId).inserted {
                hits.append(NodeSearchHit(node: node))
            }
        }
        return hits
    }
}

/// Breadth-first crawl of the server's hierarchy below a start node, kept
/// per connection so ⌘F and the browser search share it. Bounded by node
/// count and depth, a few browses run in parallel, results stream in.
@MainActor
@Observable
final class AddressSpaceIndex {
    struct Entry: Sendable {
        let nodeId: OPCUANodeId
        let displayName: String
        let browseName: String
        let nodeClass: OPCUANodeClass
        /// Index of the parent entry (nil = child of the start node).
        let parent: Int?
        /// Lower-cased match text.
        let key: String
    }

    /// UserDefaults key of the node limit (Settings in the search sheet).
    nonisolated static let limitKey = "search.crawlNodeLimit"
    nonisolated static let defaultLimit = 50_000
    nonisolated static let limitChoices = [10_000, 50_000, 200_000]
    nonisolated static let maxDepth = 24
    nonisolated static let parallelism = 4
    /// Views re-search on `revision`; during a crawl it changes at most this
    /// often (a fast server finishes a batch every few milliseconds).
    nonisolated static let revisionInterval: Duration = .milliseconds(250)

    private(set) var entries: [Entry] = []
    private(set) var isRunning = false
    private(set) var isComplete = false
    private(set) var wasTruncated = false
    private(set) var browsedCount = 0
    private(set) var lastError: String?
    /// Changes when the searchable entries changed (views re-filter on it):
    /// at most every `revisionInterval` while crawling, once at the end, and
    /// when a rebuild swaps its entries in.
    private(set) var revision = 0
    /// The entries predate the server's last model change. They stay
    /// searchable (better than an empty list) until a rebuild replaces them.
    private(set) var isOutdated = false
    /// A rebuild crawls in the background; the old entries stay searchable
    /// and are swapped for the new ones when it completes.
    private(set) var isRebuilding = false

    /// Server identity the entries belong to (ApplicationUri + namespaces).
    @ObservationIgnored private var identity: String?
    @ObservationIgnored private var startId: OPCUANodeId = .objects
    @ObservationIgnored private var startName = "Objects"
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Entries of a running rebuild (nil for a first crawl, which streams
    /// straight into `entries`).
    @ObservationIgnored private var staging: [Entry]?

    var hasResults: Bool { !entries.isEmpty }

    static var configuredLimit: Int {
        let stored = UserDefaults.standard.integer(forKey: limitKey)
        return stored > 0 ? stored : defaultLimit
    }

    /// Bumped by `reset()` when there was an index to invalidate. Views with
    /// an open search re-run on it, which schedules the rebuild
    /// (`BrowseViewModel.rebuildServerSearchIndexIfNeeded`).
    private(set) var invalidation = 0
    /// The last `reset()` made a crawl (running or done) stale that an
    /// active search should repeat (`rebuild`). Cleared by every start and discard.
    private(set) var needsRebuild = false

    // Rebuild rate limit: some plants emit model-change events every few
    // seconds, and a rebuild per event would keep the server busy with
    // browses while the index never completes.

    /// Time without model changes before an automatic rebuild starts.
    @ObservationIgnored var quietPeriod: Duration = .seconds(5)
    /// Minimum time between the starts of two crawls for automatic rebuilds.
    @ObservationIgnored var minimumRebuildInterval: Duration = .seconds(60)
    @ObservationIgnored private var lastInvalidation: ContinuousClock.Instant?
    @ObservationIgnored private var lastCrawlStart: ContinuousClock.Instant?
    /// Waits for the rate limit; one at a time.
    @ObservationIgnored private var rebuildTask: Task<Void, Never>?
    /// Starts the requested rebuild (from `scheduleRebuild`); used once.
    @ObservationIgnored private var rebuildAction: (@MainActor () -> Void)?

    /// Earliest start of an automatic rebuild (nil = now).
    var rebuildDue: ContinuousClock.Instant? {
        let quiet = lastInvalidation.map { $0 + quietPeriod }
        let spaced = lastCrawlStart.map { $0 + minimumRebuildInterval }
        switch (quiet, spaced) {
        case let (quiet?, spaced?): return max(quiet, spaced)
        case let (quiet, spaced): return quiet ?? spaced
        }
    }

    /// Drops the index when it was built for another server or namespace table.
    func validate(identity: String) {
        guard self.identity != identity else { return }
        discard()
        self.identity = identity
    }

    /// The server's address space changed: the entries are stale but stay
    /// searchable. A running crawl continues (restarting a slow crawl on
    /// every change would never finish); `rebuild` repeats it afterwards
    /// from the same start node.
    func reset() {
        guard isRunning || isComplete || !entries.isEmpty else { return }
        needsRebuild = true
        isOutdated = true
        lastInvalidation = .now
        invalidation &+= 1
    }

    /// Drops everything without a rebuild (disconnect, another server).
    func discard() {
        clear()
        needsRebuild = false
    }

    private func clear() {
        task?.cancel()
        task = nil
        cancelScheduledRebuild()
        staging = nil
        entries = []
        isRunning = false
        isRebuilding = false
        isComplete = false
        isOutdated = false
        wasTruncated = false
        browsedCount = 0
        lastError = nil
        revision &+= 1
    }

    /// Repeats the crawl a `reset()` made stale, from its start node. With
    /// entries to keep it crawls in the background and swaps them in at
    /// the end. Returns false when there was nothing to rebuild.
    @discardableResult
    func rebuild(identity: String, service: OPCUAService,
                 limit: Int = AddressSpaceIndex.configuredLimit) -> Bool {
        guard needsRebuild else { return false }
        rescan(identity: identity, service: service, limit: limit)
        return true
    }

    /// Crawls the last start node again; existing entries stay searchable
    /// until the new crawl completes.
    func rescan(identity: String, service: OPCUAService,
                limit: Int = AddressSpaceIndex.configuredLimit) {
        let (from, name) = (startId, startName)
        validate(identity: identity)
        guard hasResults else {
            start(from: from, startName: name, identity: identity, service: service, limit: limit, force: true)
            return
        }
        task?.cancel()
        cancelScheduledRebuild()
        needsRebuild = false
        staging = []
        isRebuilding = true
        browsedCount = 0
        lastError = nil
        launch(service: service, limit: limit)
    }

    /// Requests a rebuild under the rate limit: after `quietPeriod` without
    /// model changes, at most one crawl per `minimumRebuildInterval`, and
    /// not while a crawl runs (its end schedules again). `action` starts
    /// it (it checks the connection). True when a rebuild started or waits.
    @discardableResult
    func scheduleRebuild(_ action: @escaping @MainActor () -> Void) -> Bool {
        guard needsRebuild else { return false }
        rebuildAction = action
        guard !isRunning else { return true }
        if let due = rebuildDue, ContinuousClock.now < due {
            guard rebuildTask == nil else { return true }
            rebuildTask = Task { [weak self] in
                // Another model change meanwhile moves the due time.
                while let due = self?.rebuildDue, ContinuousClock.now < due {
                    try? await Task.sleep(until: due, clock: .continuous)
                    if Task.isCancelled { return }
                }
                guard let self, !Task.isCancelled else { return }
                self.rebuildTask = nil
                self.runRebuildAction()
            }
            return true
        }
        runRebuildAction()
        return true
    }

    private func runRebuildAction() {
        cancelScheduledRebuild(keepAction: true)
        guard needsRebuild, !isRunning, let action = rebuildAction else { return }
        rebuildAction = nil
        action()
    }

    private func cancelScheduledRebuild(keepAction: Bool = false) {
        rebuildTask?.cancel()
        rebuildTask = nil
        if !keepAction { rebuildAction = nil }
    }

    /// Crawls from `start` unless a complete index for it exists already.
    func start(from start: OPCUANodeId = .objects, startName: String = "Objects",
               identity: String, service: OPCUAService,
               limit: Int = AddressSpaceIndex.configuredLimit, force: Bool = false) {
        validate(identity: identity)
        if !force, startId == start, isRunning || (isComplete && !wasTruncated) { return }
        discard()
        self.identity = identity
        startId = start
        self.startName = startName
        launch(service: service, limit: limit)
    }

    private func launch(service: OPCUAService, limit: Int) {
        lastCrawlStart = .now
        isRunning = true
        task = Task { [weak self] in
            let truncated = await self?.crawl(service: service, limit: limit) ?? false
            guard let self, !Task.isCancelled else { return }
            self.finishCrawl(truncated: truncated)
        }
    }

    private func finishCrawl(truncated: Bool) {
        task = nil
        if let staged = staging {
            staging = nil
            entries = staged
            // A change during the rebuild leaves the new entries stale too.
            isOutdated = needsRebuild
            revision &+= 1
        }
        wasTruncated = truncated
        isRunning = false
        isRebuilding = false
        isComplete = true
        // A change during the crawl: the waiting request runs now.
        if needsRebuild, let action = rebuildAction {
            scheduleRebuild(action)
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        cancelScheduledRebuild()
        // A cancelled rebuild keeps the old (outdated) entries.
        staging = nil
        isRunning = false
        isRebuilding = false
    }

    /// Number of entries the running crawl has collected.
    private var crawledCount: Int { staging?.count ?? entries.count }

    /// Returns true when the node limit stopped the crawl.
    private func crawl(service: OPCUAService, limit: Int) async -> Bool {
        let clock = ContinuousClock()
        // The first results show at once.
        var lastBump = clock.now - Self.revisionInterval
        var pendingBump = false
        // The final batch (or a stop) always reaches the views.
        defer { if pendingBump { revision &+= 1 } }
        // Queue of (nodeId, entry index or nil for the start, depth).
        var queue: [(id: OPCUANodeId, entry: Int?, depth: Int)] = [(startId, nil, 0)]
        var head = 0
        var visited: Set<OPCUANodeId> = [startId]
        let hierarchical = OPCUANodeId(numericId: 33)
        while head < queue.count {
            if Task.isCancelled { return false }
            let batch = Array(queue[head..<min(head + Self.parallelism, queue.count)])
            head += batch.count
            let results = await withTaskGroup(
                of: (Int, Result<[OPCUAReferenceDescription], any Error>).self
            ) { group in
                for (offset, item) in batch.enumerated() {
                    group.addTask {
                        do {
                            return (offset, .success(try await service.browse(item.id, referenceType: hierarchical)))
                        } catch {
                            return (offset, .failure(error))
                        }
                    }
                }
                var collected = [(Int, Result<[OPCUAReferenceDescription], any Error>)]()
                for await result in group { collected.append(result) }
                return collected.sorted { $0.0 < $1.0 }
            }
            if Task.isCancelled { return false }
            var appended: [Entry] = []
            for (offset, result) in results {
                let item = batch[offset]
                browsedCount += 1
                switch result {
                case .failure(let error):
                    lastError = error.localizedDescription
                case .success(let references):
                    for ref in references where visited.insert(ref.nodeId).inserted {
                        let name = ref.displayName.isEmpty ? ref.browseName : ref.displayName
                        let entry = Entry(nodeId: ref.nodeId, displayName: name, browseName: ref.browseName,
                                          nodeClass: ref.nodeClass, parent: item.entry,
                                          key: NodeSearchMatcher.key(displayName: name, browseName: ref.browseName,
                                                                     nodeId: ref.nodeId.toString()))
                        let index = crawledCount + appended.count
                        appended.append(entry)
                        // Diagnostics of the Server object are skipped unless it is the start.
                        let isServerObject = ref.nodeId == .server && startId != .server
                        if !isServerObject, item.depth + 1 < Self.maxDepth,
                           ref.nodeClass == .object || ref.nodeClass == .variable || ref.nodeClass == .view {
                            queue.append((ref.nodeId, index, item.depth + 1))
                        }
                        if crawledCount + appended.count >= limit { break }
                    }
                }
            }
            if !appended.isEmpty {
                if staging != nil {
                    // A rebuild: the views keep searching the old entries.
                    staging?.append(contentsOf: appended)
                } else {
                    entries.append(contentsOf: appended)
                    pendingBump = true
                }
            }
            if pendingBump, lastBump.duration(to: clock.now) >= Self.revisionInterval {
                revision &+= 1
                lastBump = clock.now
                pendingBump = false
            }
            if crawledCount >= limit { return true }
        }
        return false
    }

    /// Path of an entry from the start node down to its parent.
    func path(of index: Int) -> (names: [String], ids: [OPCUANodeId]) {
        var names: [String] = []
        var ids: [OPCUANodeId] = []
        var current = entries[index].parent
        var guardCount = 0
        while let parent = current, parent < entries.count, guardCount < Self.maxDepth + 1 {
            names.append(entries[parent].displayName)
            ids.append(entries[parent].nodeId)
            current = entries[parent].parent
            guardCount += 1
        }
        names.append(startName)
        ids.append(startId)
        return (names.reversed(), ids.reversed())
    }

    /// Matching entries (by text and optional node classes), first `limit`.
    func hits(for query: String, classes: Set<OPCUANodeClass>?, limit: Int) -> [NodeSearchHit] {
        let needle = query.lowercased()
        guard !needle.isEmpty else { return [] }
        var hits: [NodeSearchHit] = []
        for index in entries.indices {
            let entry = entries[index]
            if let classes, !classes.contains(entry.nodeClass) { continue }
            guard entry.key.contains(needle) else { continue }
            let path = path(of: index)
            hits.append(NodeSearchHit(entry: entry, pathNames: path.names, pathIds: path.ids))
            if hits.count >= limit { break }
        }
        return hits
    }
}

/// Text BrowsePaths such as `/Objects/2:Line1/Motor` (OPC UA RelativePath
/// with hierarchical references; `&` escapes reserved characters).
enum BrowsePathText {
    struct Segment: Equatable, Sendable {
        let namespaceIndex: UInt16?
        let name: String
    }

    /// True when the address bar text should be read as a path, not a NodeId.
    static func looksLikePath(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("/") || (trimmed.contains("/") && OPCUANodeId.parse(trimmed) == nil
                                          && !trimmed.hasPrefix("nsu="))
    }

    /// Segments of a path; nil for an empty path or a dangling escape.
    /// `2:Name` selects namespace 2; an escaped `&:` stays part of the name.
    static func parse(_ text: String) -> [Segment]? {
        var segments: [Segment] = []
        var current = ""
        var prefix: UInt16?
        var escaping = false
        func flush() {
            let name = current.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { segments.append(Segment(namespaceIndex: prefix, name: name)) }
            current = ""
            prefix = nil
        }
        for character in text.trimmingCharacters(in: .whitespacesAndNewlines) {
            if escaping {
                current.append(character)
                escaping = false
            } else if character == "&" {
                escaping = true
            } else if character == "/" {
                flush()
            } else if character == ":", prefix == nil,
                      let ns = UInt16(current.trimmingCharacters(in: .whitespaces)) {
                prefix = ns
                current = ""
            } else {
                current.append(character)
            }
        }
        guard !escaping else { return nil }
        flush()
        return segments.isEmpty ? nil : segments
    }

    /// Path text for a node's ancestors and itself (BrowseNames, escaped).
    @MainActor
    static func text(for node: BrowseTreeNode) -> String {
        "/" + node.path.map { escape($0.browseName) }.joined(separator: "/")
    }

    /// Escapes reserved characters of a BrowseName (`ns:` prefix kept).
    static func escape(_ browseName: String) -> String {
        var prefix = ""
        var name = Substring(browseName)
        if let colon = browseName.firstIndex(of: ":"), UInt16(browseName[..<colon]) != nil {
            prefix = String(browseName[...colon])
            name = browseName[browseName.index(after: colon)...]
        }
        var escaped = ""
        for character in name {
            // Without a namespace prefix a "12:" inside the name would read as one.
            if "/&".contains(character) || (character == ":" && prefix.isEmpty) {
                escaped.append("&")
            }
            escaped.append(character)
        }
        return prefix + escaped
    }

    /// Reference whose BrowseName (`ns:Name`, or plain for ns 0) matches the
    /// segment; without a namespace any namespace matches, then DisplayName.
    static func match(_ segment: Segment, in references: [OPCUAReferenceDescription]) -> OPCUAReferenceDescription? {
        match(segment, in: references, browseName: \.browseName, displayName: \.displayName)
    }

    static func match<Item>(_ segment: Segment, in items: [Item],
                            browseName: (Item) -> String, displayName: (Item) -> String) -> Item? {
        func split(_ name: String) -> (UInt16, String) {
            if let colon = name.firstIndex(of: ":"), let ns = UInt16(name[..<colon]) {
                return (ns, String(name[name.index(after: colon)...]))
            }
            return (0, name)
        }
        if let ns = segment.namespaceIndex {
            return items.first {
                let (itemNs, name) = split(browseName($0))
                return itemNs == ns && name == segment.name
            }
        }
        return items.first { split(browseName($0)).1 == segment.name }
            ?? items.first { displayName($0) == segment.name }
            ?? items.first { split(browseName($0)).1.caseInsensitiveCompare(segment.name) == .orderedSame }
    }
}

extension BrowseViewModel {
    /// A segment that matched no reference below `parent`.
    private struct PathMiss: Error {
        let index: Int
        let parent: OPCUANodeId
    }

    /// Resolves a text BrowsePath (from Root, or from Objects when the first
    /// segment isn't below Root). Runs of `ns:Name` segments go to the
    /// server in one TranslateBrowsePathsToNodeIds request; segments without
    /// a namespace (any namespace, then DisplayName) and servers without
    /// that service fall back to browsing. Returns the target and the
    /// NodeIds above it, for placing it in the tree.
    func resolveBrowsePath(_ text: String) async throws -> (nodeId: OPCUANodeId, path: [OPCUANodeId]) {
        guard let segments = BrowsePathText.parse(text) else {
            throw OPCUAError.operationFailed(String(localized: "The path is empty."))
        }
        // `prefix` holds the nodes above the first segment, Root excluded
        // (it is not a tree row).
        var prefix: [OPCUANodeId] = []
        var nodes: [OPCUANodeId]
        do {
            nodes = try await resolveSegments(segments, from: .root)
        } catch let miss as PathMiss where miss.index == 0 {
            prefix = [.objects]
            do {
                nodes = try await resolveSegments(segments, from: .objects)
            } catch let miss as PathMiss {
                throw Self.missError(segments[miss.index], parent: miss.parent)
            }
        } catch let miss as PathMiss {
            throw Self.missError(segments[miss.index], parent: miss.parent)
        }
        guard let target = nodes.popLast() else {
            throw OPCUAError.operationFailed(String(localized: "The path is empty."))
        }
        return (target, prefix + nodes)
    }

    /// One NodeId per segment, starting below `start`. Throws `PathMiss`
    /// for the first segment without a match.
    private func resolveSegments(_ segments: [BrowsePathText.Segment],
                                 from start: OPCUANodeId) async throws -> [OPCUANodeId] {
        let service = main.opcuaService
        var useTranslate = true
        var result: [OPCUANodeId] = []
        var current = start
        var index = 0
        while index < segments.count {
            if Task.isCancelled { throw CancellationError() }
            if useTranslate, segments[index].namespaceIndex != nil {
                var end = index
                var names: [OPCUAQualifiedName] = []
                while end < segments.count, let ns = segments[end].namespaceIndex {
                    names.append(OPCUAQualifiedName(namespaceIndex: ns, name: segments[end].name))
                    end += 1
                }
                pathResolutionCounts.translates += 1
                if let resolved = try? await service.translateBrowsePath(start: current, segments: names),
                   resolved.count == names.count, let last = resolved.last {
                    result += resolved
                    current = last
                    index = end
                    continue
                }
                // A miss in the run, or no TranslateBrowsePaths support: the
                // rest is browsed segment by segment, which names the miss.
                useTranslate = false
                if Task.isCancelled { throw CancellationError() }
            }
            pathResolutionCounts.browses += 1
            let references = try await service.browse(current, referenceType: .hierarchicalReferences)
            guard let next = BrowsePathText.match(segments[index], in: references) else {
                throw PathMiss(index: index, parent: current)
            }
            result.append(next.nodeId)
            current = next.nodeId
            index += 1
        }
        return result
    }

    private static func missError(_ segment: BrowsePathText.Segment, parent: OPCUANodeId) -> OPCUAError {
        let shown = segment.namespaceIndex.map { "\($0):\(segment.name)" } ?? segment.name
        return OPCUAError.operationFailed(String(localized: "No node \"\(shown)\" below \(parent.toString())."))
    }

    /// Identity of the connected server for caches (ApplicationUri,
    /// endpoint and namespace table).
    var serverIdentity: String {
        let uri = main.serverInfo?.applicationUri ?? ""
        let endpoint = main.opcuaService.endpointUrl ?? main.serverUrl
        return "\(uri)|\(endpoint)|\(main.namespaceArray.joined(separator: "|"))"
    }

    /// Starts (or reuses) the server-wide search index. A forced rescan of
    /// an existing index keeps it searchable until the new crawl is done.
    func startServerSearchIndex(force: Bool = false) {
        if force, searchIndex.hasResults {
            searchIndex.rescan(identity: serverIdentity, service: main.opcuaService)
        } else {
            searchIndex.start(identity: serverIdentity, service: main.opcuaService, force: force)
        }
    }

    /// Repeats a crawl the server's model change made stale (see
    /// `AddressSpaceIndex.reset`), rate limited by the index. Open searches
    /// call it when they run (on typing, new results, a model change and a
    /// restored connection). True when a rebuild started or waits.
    @discardableResult
    func rebuildServerSearchIndexIfNeeded() -> Bool {
        guard searchIndex.needsRebuild, main.opcuaService.isConnected else { return false }
        return searchIndex.scheduleRebuild { [weak self] in
            // Disconnected meanwhile: the request stays open, and the views
            // ask again when the connection is back.
            guard let self, self.main.opcuaService.isConnected else { return }
            self.searchIndex.rebuild(identity: self.serverIdentity, service: self.main.opcuaService)
        }
    }
}
