//
//  AddressSpaceCrawler.swift
//  OPC_player
//
//  Walks the address space below a start node (used by the explorer windows)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Observation

/// One hierarchical reference as the crawler needs it (decoupled from the
/// bridge type so tests can feed an address space without a server).
nonisolated struct CrawlReference: Sendable, Hashable {
    let nodeId: OPCUANodeId
    let browseName: String
    let displayName: String
    let nodeClass: OPCUANodeClass
    let typeDefinition: OPCUANodeId?
}

/// Result of browsing one node: its children, and whether the server had more
/// than the requested limit (the continuation point is released by the bridge).
nonisolated struct CrawlBrowseResult: Sendable {
    let references: [CrawlReference]
    let truncated: Bool
}

/// What the crawler browses with. `OPCUAService` conforms; tests use a fake.
@MainActor
protocol AddressSpaceBrowsing: AnyObject {
    /// Session usable right now (a failure while false is an interruption,
    /// not a broken node).
    var crawlerIsConnected: Bool { get }
    /// Nodes per Browse request the server accepts.
    var crawlerBatchSize: Int { get }
    /// Hierarchical forward references of every node, 1:1 with `nodes`.
    func crawlerBrowse(_ nodes: [OPCUANodeId], limitPerNode: Int) async -> [Result<CrawlBrowseResult, any Error>]
}

extension OPCUAService: AddressSpaceBrowsing {
    var crawlerIsConnected: Bool { isConnected }

    var crawlerBatchSize: Int {
        let limit = Int(serverCapabilities.operationLimits.maxNodesPerBrowse)
        return limit > 0 ? min(limit, 100) : 100
    }

    /// The nodes of one wave in one multi-node Browse (`browseMultiple`:
    /// chunked by MaxNodesPerBrowse, continuation points drained with
    /// batched BrowseNext and released at the limit). Results are 1:1 with
    /// `nodes`; a node the server rejects fails alone, and `truncated` feeds
    /// the incomplete-scan report.
    func crawlerBrowse(_ nodes: [OPCUANodeId], limitPerNode: Int) async -> [Result<CrawlBrowseResult, any Error>] {
        guard !nodes.isEmpty else { return [] }
        // limitPerNode 0 means "all" to browseMultiple; the crawler always has a bound.
        let results = await browseMultiple(nodes, referenceType: .hierarchicalReferences,
                                           limitPerNode: max(limitPerNode, 1))
        return results.map { result in
            switch result {
            case .success(let browse):
                let refs = browse.references.map {
                    CrawlReference(nodeId: $0.nodeId, browseName: $0.browseName, displayName: $0.displayName,
                                   nodeClass: $0.nodeClass, typeDefinition: $0.typeDefinition)
                }
                return .success(CrawlBrowseResult(references: refs, truncated: browse.truncated))
            case .failure(let error):
                return .failure(error)
            }
        }
    }
}

/// Breadth-first crawl of the hierarchical references below a root. One
/// instance per connection is shared by the explorer windows
/// (`ExplorerConnectionContext`): each window states which node classes it
/// needs expanded, and the crawl serves the union.
@MainActor
@Observable
final class AddressSpaceCrawler {
    struct Item: Identifiable, Hashable, Sendable {
        let nodeId: OPCUANodeId
        let displayName: String
        let browseName: String
        let nodeClass: OPCUANodeClass
        let typeDefinition: OPCUANodeId?
        /// Hierarchical parent (the object a method is called on).
        let parentId: OPCUANodeId
        /// Display names from the start node down to the parent.
        let path: [String]
        /// Node id; for methods "object|method", because one method node can be
        /// a component of many objects (instances of a type share it).
        let id: String

        init(nodeId: OPCUANodeId, displayName: String, browseName: String, nodeClass: OPCUANodeClass,
             typeDefinition: OPCUANodeId?, parentId: OPCUANodeId, path: [String]) {
            self.nodeId = nodeId
            self.displayName = displayName
            self.browseName = browseName
            self.nodeClass = nodeClass
            self.typeDefinition = typeDefinition
            self.parentId = parentId
            self.path = path
            self.id = nodeClass == .method ? Self.methodKey(object: parentId, method: nodeId) : nodeId.toString()
        }

        /// Same format as `MethodCallSession.key(for:)`.
        static func methodKey(object: OPCUANodeId, method: OPCUANodeId) -> String {
            "\(object.toString())|\(method.toString())"
        }

        var pathString: String { path.joined(separator: " › ") }
    }

    /// Where and how far to scan.
    struct Options: Equatable, Sendable {
        var root: OPCUANodeId = .objects
        var rootName = "Objects"
        /// Nodes browsed (expanded) before the scan pauses.
        var maxNodes = Options.defaultMaxNodes
        var maxDepth = Options.defaultMaxDepth

        static let defaultMaxNodes = 20_000
        static let defaultMaxDepth = 14
        static let maxNodesKey = "explorer.scan.maxNodes"
        static let maxDepthKey = "explorer.scan.maxDepth"
        static let nodeLimitRange = 100...1_000_000
        static let depthLimitRange = 1...64

        /// Limits from the settings (scan options).
        static var stored: Options {
            var options = Options()
            let defaults = UserDefaults.standard
            let nodes = defaults.integer(forKey: maxNodesKey)
            let depth = defaults.integer(forKey: maxDepthKey)
            if nodes > 0 { options.maxNodes = min(max(nodes, nodeLimitRange.lowerBound), nodeLimitRange.upperBound) }
            if depth > 0 { options.maxDepth = min(max(depth, depthLimitRange.lowerBound), depthLimitRange.upperBound) }
            return options
        }

        var isDefaultRoot: Bool { root == .objects }
    }

    /// Why a scan ended before the queue was empty.
    enum StopReason: Equatable, Sendable {
        case cancelled
        case nodeLimit
        /// The session dropped; the scan continues after the reconnect.
        case interrupted
        /// More nodes than the crawler keeps in memory.
        case itemLimit
    }

    private struct Entry {
        let node: OPCUANodeId
        let nodeClass: OPCUANodeClass
        let path: [String]
        let depth: Int
    }

    private(set) var items: [Item] = []
    /// Nodes browsed so far (the node limit counts these).
    private(set) var visitedCount = 0
    private(set) var isRunning = false
    /// nil after a complete scan (or before the first one).
    private(set) var stopReason: StopReason?
    /// Nodes whose browse failed after retries (node id -> message).
    private(set) var failedNodes: [String: String] = [:]
    /// Nodes not browsed because they lie at the depth limit.
    private(set) var depthLimitedCount = 0
    /// Nodes with more children than one browse returned.
    private(set) var truncatedNodeCount = 0
    private(set) var lastError: String?
    private(set) var options = Options()
    /// Node classes whose children are browsed.
    private(set) var expandedClasses: Set<OPCUANodeClass> = [.object]
    /// Bumped by every fresh start, so consumers drop indexes of an old scan.
    private(set) var generation = 0
    /// A scan ran (or runs) since the last reset.
    private(set) var hasStarted = false
    /// Nodes still waiting to be browsed.
    private(set) var pendingCount = 0

    /// Memory bound for collected nodes, independent of the browse limit.
    @ObservationIgnored var maxItems = 500_000
    /// Children read per node at most (the rest is reported as truncated).
    @ObservationIgnored var maxReferencesPerNode = 100_000
    /// Tries of a browse before the node counts as failed.
    @ObservationIgnored var maxAttempts = 3
    /// Pause before a retry (multiplied by the attempt).
    @ObservationIgnored var retryDelay: Duration = .milliseconds(400)

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var runId = 0
    @ObservationIgnored private weak var browser: (any AddressSpaceBrowsing)?
    @ObservationIgnored private var queue: [Entry] = []
    @ObservationIgnored private var head = 0
    @ObservationIgnored private var visited: Set<String> = []
    @ObservationIgnored private var methodKeys: Set<String> = []
    /// Collected nodes of a class not expanded yet (variables while only the
    /// Methods window asked); queued when a window needs them.
    @ObservationIgnored private var deferred: [Entry] = []
    @ObservationIgnored private var depthLimited: [Entry] = []
    @ObservationIgnored private var failedEntries: [String: Entry] = [:]
    @ObservationIgnored private var attempts: [String: Int] = [:]
    @ObservationIgnored private var pendingItems: [Item] = []
    /// Nodes per wave right now. Halved when a whole request fails (a server
    /// that enforces a lower MaxNodesPerBrowse than it reports, or times out
    /// on big requests); grows back after a run of good waves. nil = the
    /// server's batch size.
    @ObservationIgnored private var adaptiveWaveSize: Int?
    @ObservationIgnored private var goodWavesSinceShrink = 0
    /// Good waves before the wave size doubles again. Doubles itself whenever
    /// a regrown size fails again, so a server with a hidden limit costs a
    /// failed request only rarely.
    @ObservationIgnored private var regrowthInterval = AddressSpaceCrawler.initialRegrowthInterval
    /// Size the wave grew back to and that has not succeeded yet.
    @ObservationIgnored private var untestedRegrowth: Int?
    nonisolated static let initialRegrowthInterval = 4
    nonisolated static let maxRegrowthInterval = 256

    /// Every node below the root was browsed without a gap.
    var isComplete: Bool {
        hasStarted && !isRunning && stopReason == nil && failedNodes.isEmpty
            && depthLimitedCount == 0 && truncatedNodeCount == 0
    }

    /// The scan can go on where it stopped (limit, cancel, interruption).
    var canResume: Bool { !isRunning && stopReason != nil && stopReason != .itemLimit && pendingCount > 0 }

    /// Something was cut by a limit.
    var wasTruncated: Bool {
        stopReason == .nodeLimit || stopReason == .itemLimit || truncatedNodeCount > 0 || depthLimitedCount > 0
    }

    // Control

    /// Fresh scan with `options`, expanding `expand` (objects always).
    func start(options: Options, expand: Set<OPCUANodeClass>, browser: any AddressSpaceBrowsing) {
        clear()
        self.options = options
        expandedClasses = expand.union([.object])
        self.browser = browser
        hasStarted = true
        visited = [options.root.toString()]
        queue = [Entry(node: options.root, nodeClass: .object, path: [options.rootName], depth: 0)]
        pendingCount = 1
        run()
    }

    /// Scan below `root` with the stored limits.
    func start(from root: OPCUANodeId = .objects, rootName: String = "Objects",
               classes: Set<OPCUANodeClass>, service: OPCUAService) {
        var options = Options.stored
        options.root = root
        options.rootName = rootName
        start(options: options, expand: classes.intersection([.object, .variable]), browser: service)
    }

    /// Adds node classes to expand. Already collected nodes of those classes
    /// are queued, so a second window never needs a second scan.
    func requireExpansion(_ classes: Set<OPCUANodeClass>, browser: any AddressSpaceBrowsing) {
        let added = classes.subtracting(expandedClasses)
        guard !added.isEmpty else { return }
        expandedClasses.formUnion(added)
        guard hasStarted else { return }
        var keep: [Entry] = []
        var moved = false
        for entry in deferred {
            if added.contains(entry.nodeClass) {
                place(entry)
                moved = true
            } else {
                keep.append(entry)
            }
        }
        deferred = keep
        guard moved else { return }
        self.browser = browser
        // A finished scan goes on; a stopped one waits for the user.
        if !isRunning, stopReason == nil { run() }
    }

    /// Continues a scan that stopped; after the node limit with `extraNodes` more.
    func resume(browser: any AddressSpaceBrowsing, extraNodes: Int = 0) {
        guard !isRunning, hasStarted else { return }
        if extraNodes > 0 { options.maxNodes += extraNodes }
        self.browser = browser
        run()
    }

    /// Browses failed nodes again; with `deeper` also the nodes at the depth limit.
    func retryFailed(browser: any AddressSpaceBrowsing, deeper: Int = 0) {
        guard !isRunning, hasStarted else { return }
        for entry in failedEntries.values { queueFront(entry) }
        failedEntries = [:]
        failedNodes = [:]
        attempts = [:]
        if deeper > 0 {
            options.maxDepth += deeper
            let waiting = depthLimited
            depthLimited = []
            depthLimitedCount = 0
            for entry in waiting { place(entry) }
        }
        self.browser = browser
        run()
    }

    /// User stop: the queue is kept, `resume` goes on.
    func cancel() {
        guard isRunning else { return }
        stopTask()
        stopReason = .cancelled
    }

    /// Session lost: stop without counting failures; `resume` goes on.
    func interrupt() {
        guard isRunning else { return }
        stopTask()
        stopReason = .interrupted
    }

    /// Drop everything (another server, or a namespace table that changed).
    func reset() {
        clear()
        hasStarted = false
    }

    private func clear() {
        stopTask()
        generation += 1
        items = []
        pendingItems = []
        visitedCount = 0
        stopReason = nil
        failedNodes = [:]
        failedEntries = [:]
        attempts = [:]
        adaptiveWaveSize = nil
        goodWavesSinceShrink = 0
        regrowthInterval = Self.initialRegrowthInterval
        untestedRegrowth = nil
        depthLimitedCount = 0
        depthLimited = []
        truncatedNodeCount = 0
        lastError = nil
        visited = []
        methodKeys = []
        deferred = []
        queue = []
        head = 0
        pendingCount = 0
    }

    private func stopTask() {
        task?.cancel()
        task = nil
        runId += 1
        isRunning = false
        flushItems()
    }

    private func run() {
        guard let browser else { return }
        task?.cancel()
        runId += 1
        let id = runId
        stopReason = nil
        isRunning = true
        task = Task { [weak self] in
            await self?.crawl(browser: browser, runId: id)
        }
    }

    // Queue

    private func place(_ entry: Entry) {
        if entry.depth >= options.maxDepth {
            depthLimited.append(entry)
            depthLimitedCount += 1
        } else {
            enqueue(entry)
        }
    }

    private func enqueue(_ entry: Entry) {
        // Drop the consumed front now and then; the queue can reach 100k entries.
        if head > 4096, head * 2 > queue.count {
            queue.removeFirst(head)
            head = 0
        }
        queue.append(entry)
        pendingCount = queue.count - head
    }

    private func queueFront(_ entry: Entry) {
        if head > 0 {
            head -= 1
            queue[head] = entry
        } else {
            queue.insert(entry, at: 0)
        }
        pendingCount = queue.count - head
    }

    private func flushItems() {
        guard !pendingItems.isEmpty else { return }
        items.append(contentsOf: pendingItems)
        pendingItems.removeAll(keepingCapacity: true)
    }

    // Crawl

    private func crawl(browser: any AddressSpaceBrowsing, runId id: Int) async {
        let scan = generation
        while head < queue.count {
            if Task.isCancelled || id != runId { return }
            let budget = options.maxNodes - visitedCount
            guard budget > 0 else {
                finish(.nodeLimit)
                return
            }
            // One wave = one Browse request's worth of nodes.
            let batchSize = max(browser.crawlerBatchSize, 1)
            let waveSize = min(adaptiveWaveSize ?? batchSize, batchSize)
            let count = min(waveSize, budget, queue.count - head)
            let wave = Array(queue[head..<head + count])
            let room = max(1, min(maxReferencesPerNode, maxItems - visited.count))
            let results = await browser.crawlerBrowse(wave.map(\.node), limitPerNode: room)
            // Superseded while waiting (cancel, interrupt, restart): the wave
            // stays queued, so a resume browses it again.
            if Task.isCancelled || id != runId { return }
            // Every slot failed while the session is up: most likely the request
            // as a whole (an unreported per-request limit, a timeout, a response
            // too large), not each node. Browse the wave again in halves without
            // charging the nodes an attempt; at one node per request the
            // failures count normally.
            if count > 1, results.count == wave.count, browser.crawlerIsConnected,
               let error = Self.wholeRequestError(results) {
                lastError = error.localizedDescription
                if untestedRegrowth == count {
                    regrowthInterval = min(regrowthInterval * 2, Self.maxRegrowthInterval)
                }
                untestedRegrowth = nil
                adaptiveWaveSize = max(1, count / 2)
                goodWavesSinceShrink = 0
                continue
            }
            regrowWaveSize(after: results, batchSize: batchSize)
            head += count
            pendingCount = queue.count - head

            var retry: [Entry] = []
            var interrupted: [Entry] = []
            for (entry, result) in zip(wave, results) {
                switch result {
                case .success(let browse):
                    visitedCount += 1
                    attempts[entry.node.toString()] = nil
                    if browse.truncated { truncatedNodeCount += 1 }
                    process(browse.references, of: entry)
                case .failure(let error):
                    // A dropped session is no fault of the node.
                    if error is CancellationError || !browser.crawlerIsConnected {
                        interrupted.append(entry)
                        continue
                    }
                    let key = entry.node.toString()
                    let attempt = (attempts[key] ?? 0) + 1
                    attempts[key] = attempt
                    lastError = error.localizedDescription
                    if attempt < maxAttempts {
                        retry.append(entry)
                    } else {
                        failedNodes[key] = error.localizedDescription
                        failedEntries[key] = entry
                    }
                }
            }
            if results.count < wave.count { interrupted.append(contentsOf: wave[results.count...]) }

            // Publish in chunks so the UI fills progressively.
            if pendingItems.count >= 200 || head == queue.count { flushItems() }

            if !interrupted.isEmpty {
                for entry in interrupted.reversed() { queueFront(entry) }
                if !browser.crawlerIsConnected {
                    finish(.interrupted)
                    return
                }
            }
            if visited.count >= maxItems {
                finish(.itemLimit)
                return
            }
            if !retry.isEmpty {
                // Back off once per wave; a slow server gets room to recover.
                let attempt = retry.map { attempts[$0.node.toString()] ?? 1 }.max() ?? 1
                try? await Task.sleep(for: retryDelay * attempt)
                // A cancel or interrupt keeps the retries for a resume; a new
                // scan (other root or server) must never get them.
                guard scan == generation else { return }
                for entry in retry { enqueue(entry) }
                if Task.isCancelled || id != runId { return }
            }
        }
        finish(nil)
    }

    /// The shared error when every result of a wave failed (cancellation excluded).
    private static func wholeRequestError(_ results: [Result<CrawlBrowseResult, any Error>]) -> (any Error)? {
        var first: (any Error)?
        for result in results {
            guard case .failure(let error) = result, !(error is CancellationError) else { return nil }
            if first == nil { first = error }
        }
        return first
    }

    /// After a shrink, a run of waves with at least one success doubles the
    /// size again (capped at the server's batch size), so one bad stretch of
    /// nodes does not slow the rest of the scan down for good.
    private func regrowWaveSize(after results: [Result<CrawlBrowseResult, any Error>], batchSize: Int) {
        guard results.contains(where: { if case .success = $0 { true } else { false } }) else { return }
        untestedRegrowth = nil
        guard let size = adaptiveWaveSize else { return }
        goodWavesSinceShrink += 1
        guard goodWavesSinceShrink >= regrowthInterval else { return }
        goodWavesSinceShrink = 0
        let grown = min(size * 2, batchSize)
        untestedRegrowth = grown
        adaptiveWaveSize = grown >= batchSize ? nil : grown
    }

    private func finish(_ reason: StopReason?) {
        flushItems()
        stopReason = reason
        isRunning = false
        task = nil
    }

    private func process(_ references: [CrawlReference], of entry: Entry) {
        let parent = entry.node
        for ref in references {
            let name = ref.displayName.isEmpty ? ref.browseName : ref.displayName
            if ref.nodeClass == .method {
                // Per object: a shared method node belongs to every instance.
                guard methodKeys.insert(Item.methodKey(object: parent, method: ref.nodeId)).inserted else { continue }
                pendingItems.append(Item(nodeId: ref.nodeId, displayName: name, browseName: ref.browseName,
                                         nodeClass: .method, typeDefinition: ref.typeDefinition,
                                         parentId: parent, path: entry.path))
                continue
            }
            guard visited.count < maxItems else { return }
            guard visited.insert(ref.nodeId.toString()).inserted else { continue }
            guard ref.nodeClass == .object || ref.nodeClass == .variable else { continue }
            pendingItems.append(Item(nodeId: ref.nodeId, displayName: name, browseName: ref.browseName,
                                     nodeClass: ref.nodeClass, typeDefinition: ref.typeDefinition,
                                     parentId: parent, path: entry.path))
            // The standard Server object (diagnostics, i=2253) is skipped
            // unless it is the start node.
            if ref.nodeId == OPCUANodeId(numericId: 2253) && options.root != ref.nodeId { continue }
            let child = Entry(node: ref.nodeId, nodeClass: ref.nodeClass, path: entry.path + [name],
                              depth: entry.depth + 1)
            if expandedClasses.contains(ref.nodeClass) {
                place(child)
            } else {
                deferred.append(child)
            }
        }
    }
}
