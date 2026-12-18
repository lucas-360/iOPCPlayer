//
//  MethodExplorerModel.swift
//  OPC_player
//
//  Crawl index, program detection, method infos and program state for the
//  Methods & Programs window
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Observation

enum MethodExplorerSelection: Hashable {
    case program(String)
    /// Item id of the method ("object|method").
    case method(String)
}

enum MethodExplorerFilter: Hashable {
    case all, programs, methods
}

/// Standard states of ProgramStateMachineType (Part 10), from the state's
/// NodeId; the localized name only as a fallback.
nonisolated enum ProgramStateKind: Equatable, Sendable {
    case ready, running, suspended, halted, other

    static let readyId = "i=2400"
    static let runningId = "i=2402"
    static let suspendedId = "i=2404"
    static let haltedId = "i=2406"

    init(stateId: String?, text: String?) {
        switch stateId {
        case Self.readyId?: self = .ready
        case Self.runningId?: self = .running
        case Self.suspendedId?: self = .suspended
        case Self.haltedId?: self = .halted
        default: self = Self.fromText(text)
        }
    }

    /// Servers without CurrentState/Id: English and German names.
    private static func fromText(_ text: String?) -> ProgramStateKind {
        guard let text = text?.lowercased(), !text.isEmpty else { return .other }
        if text.contains("running") || text.contains("läuft") || text.contains("in betrieb") { return .running }
        if text.contains("suspend") || text.contains("unterbrochen") || text.contains("pausiert") { return .suspended }
        if text.contains("halt") || text.contains("angehalten") || text.contains("gestoppt") { return .halted }
        if text.contains("ready") || text.contains("bereit") { return .ready }
        return .other
    }
}

@MainActor
@Observable
final class MethodExplorerModel {
    typealias Item = AddressSpaceCrawler.Item

    struct Program: Identifiable {
        let object: Item
        let methods: [Item]
        let currentStateId: OPCUANodeId?
        let lastTransitionId: OPCUANodeId?
        var id: String { object.id }
        var name: String { object.displayName }
        /// Path of the parent, without the Objects root.
        var parentPath: String { MethodExplorerModel.displayPath(object.path) }
    }

    struct MethodGroup: Identifiable {
        let parentId: OPCUANodeId
        let name: String
        let path: [String]
        let methods: [Item]
        var id: String { parentId.toString() }
        /// Path above the parent object.
        var parentPath: String { MethodExplorerModel.displayPath(Array(path.dropLast())) }
    }

    struct Index {
        var programs: [Program] = []
        var groups: [MethodGroup] = []
        /// By item id ("object|method"): a shared method node once per object.
        var methodsById: [String: Item] = [:]
        var programsById: [String: Program] = [:]
    }

    struct Transition: Equatable, Identifiable {
        let name: String
        let time: Date?
        var id: String { "\(name)|\(time?.timeIntervalSince1970 ?? 0)" }
    }

    struct ProgramState: Equatable {
        var currentState: String?
        /// CurrentState/Id (NodeId of the state), the reliable identity.
        var currentStateId: String?
        var lastTransition: String?
        var transitionTime: Date?
        /// Transitions seen while the program was shown (newest first). The
        /// TransitionTime reveals a change even when the state is the same again.
        var recentTransitions: [Transition] = []
        var hasStateVariables = true
        var error: String?
        /// A read succeeded once: later changes of LastTransition are new.
        /// A failed first read sets only `error` and is no baseline.
        var hasBaseline = false
        /// Watch: the newest transition was recorded before its name arrived
        /// (TransitionTime came in an earlier publish than LastTransition).
        var awaitsTransitionName = false
        /// Watch: LastTransition changed, its TransitionTime is still to come.
        var awaitsTransitionTime = false

        var kind: ProgramStateKind { ProgramStateKind(stateId: currentStateId, text: currentState) }
    }

    struct ExecutableFlags: Equatable {
        let executable: Bool
        let userExecutable: Bool
    }

    /// Variable nodes of one program's state machine.
    struct StateNodes: Equatable {
        var current: OPCUANodeId?
        var currentId: OPCUANodeId?
        var last: OPCUANodeId?
        var transitionTime: OPCUANodeId?
        var isEmpty: Bool { current == nil && last == nil }
    }

    static let programStateMachineType = OPCUANodeId(numericId: 2391)
    static let programMethodNames: Set<String> = ["start", "suspend", "resume", "halt", "reset"]
    /// Transitions kept per program.
    static let transitionHistoryLimit = 10

    /// Scan of the connection, shared with the Data Points window.
    let crawler: AddressSpaceCrawler
    private(set) var isClassifying = false
    /// Types whose check failed (browse error); retried later.
    private(set) var unclassifiedTypeCount = 0
    private(set) var methodInfos: [String: OPCUAMethodInfo] = [:]
    private(set) var methodInfoErrors: [String: String] = [:]
    private(set) var programStates: [String: ProgramState] = [:]
    private(set) var executableFlags: [String: ExecutableFlags] = [:]
    /// Bumped when type classification found new answers.
    private var typeRevision = 0

    // Window state per connection (kept across server switches)
    var selection: MethodExplorerSelection?
    var searchText = ""
    var filter: MethodExplorerFilter = .all
    var showHistory = false
    var collapsedGroups: Set<String> = []

    @ObservationIgnored private weak var service: OPCUAService?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var programTypeCache: [String: Bool] = [:]
    @ObservationIgnored private var classifyAttempts: [String: Int] = [:]
    @ObservationIgnored private var cachedIndex: (generation: Int, count: Int, revision: Int, index: Index)?
    @ObservationIgnored private var stateNodes: [String: StateNodes] = [:]
    /// Programs whose state a live value watch delivers right now (count per
    /// program id: two views may show the same program).
    @ObservationIgnored private var liveWatches: [String: Int] = [:]
    @ObservationIgnored private var loadingInfos: Set<String> = []
    @ObservationIgnored private var classifyTask: Task<Void, Never>?
    @ObservationIgnored private var classifyRun = 0

    init(crawler: AddressSpaceCrawler = AddressSpaceCrawler()) {
        self.crawler = crawler
    }

    // Lifecycle

    func attach(service: OPCUAService) {
        self.service = service
    }

    /// A new scan started (Reload or another root): every cache is rebuilt.
    func scanRestarted() {
        stopClassification()
        generation += 1
        programTypeCache = [:]
        classifyAttempts = [:]
        unclassifiedTypeCount = 0
        cachedIndex = nil
        stateNodes = [:]
        methodInfos = [:]
        methodInfoErrors = [:]
        programStates = [:]
        executableFlags = [:]
    }

    /// Another server: also the window state.
    func reset() {
        scanRestarted()
        selection = nil
        collapsedGroups = []
    }

    /// Session back: unfinished type checks go on.
    func connectionRestored() {
        if let service { itemsDidChange(service: service) }
    }

    /// Window closed: no more type checks; they continue on reopen.
    func suspend() {
        stopClassification()
    }

    /// Legacy name of `suspend()`.
    func stop() {
        stopClassification()
    }

    private func stopClassification() {
        classifyTask?.cancel()
        classifyTask = nil
        classifyRun += 1
        isClassifying = false
    }

    // Index

    var index: Index {
        let items = crawler.items
        let revision = typeRevision
        let generation = crawler.generation
        if let cachedIndex, cachedIndex.generation == generation, cachedIndex.count == items.count,
           cachedIndex.revision == revision {
            return cachedIndex.index
        }
        let built = Self.buildIndex(items, programTypes: programTypeCache)
        cachedIndex = (generation, items.count, revision, built)
        return built
    }

    static func buildIndex(_ items: [Item], programTypes: [String: Bool]) -> Index {
        var objects: [Item] = []
        var methodsByParent: [String: [Item]] = [:]
        var currentState: [String: OPCUANodeId] = [:]
        var lastTransition: [String: OPCUANodeId] = [:]
        for item in items {
            switch item.nodeClass {
            case .object:
                objects.append(item)
            case .method:
                methodsByParent[item.parentId.toString(), default: []].append(item)
            case .variable:
                switch localName(item.browseName) {
                case "CurrentState": currentState[item.parentId.toString()] = item.nodeId
                case "LastTransition": lastTransition[item.parentId.toString()] = item.nodeId
                default: break
                }
            default:
                break
            }
        }

        var index = Index()
        for object in objects {
            let methods = methodsByParent[object.id] ?? []
            let isProgramType = object.typeDefinition.map { programTypes[$0.toString()] == true } ?? false
            let inProgramsFolder = !methods.isEmpty
                && object.path.last?.caseInsensitiveCompare("Programs") == .orderedSame
            let hasStateMachineMethods = currentState[object.id] != nil
                && methods.contains { programMethodNames.contains(localName($0.browseName).lowercased()) }
            guard isProgramType || inProgramsFolder || hasStateMachineMethods else { continue }
            let program = Program(object: object, methods: sortedProgramMethods(methods),
                                  currentStateId: currentState[object.id],
                                  lastTransitionId: lastTransition[object.id])
            index.programs.append(program)
            index.programsById[program.id] = program
        }
        index.programs.sort { pathOrder(($0.parentPath, $0.name), ($1.parentPath, $1.name)) }

        for (parentKey, methods) in methodsByParent {
            for method in methods { index.methodsById[method.id] = method }
            // Program methods are listed with their program.
            guard index.programsById[parentKey] == nil, let first = methods.first else { continue }
            index.groups.append(MethodGroup(
                parentId: first.parentId,
                name: first.path.last ?? parentKey,
                path: first.path,
                methods: methods.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }))
        }
        index.groups.sort { pathOrder(($0.parentPath, $0.name), ($1.parentPath, $1.name)) }
        return index
    }

    /// State machine methods first, in their natural order.
    private static func sortedProgramMethods(_ methods: [Item]) -> [Item] {
        let order = ["start", "suspend", "resume", "halt", "reset"]
        return methods.sorted { lhs, rhs in
            let l = order.firstIndex(of: localName(lhs.browseName).lowercased()) ?? order.count
            let r = order.firstIndex(of: localName(rhs.browseName).lowercased()) ?? order.count
            if l != r { return l < r }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    /// Finder-like ordering of (path, name) pairs.
    private static func pathOrder(_ lhs: (String, String), _ rhs: (String, String)) -> Bool {
        let first = lhs.0.localizedStandardCompare(rhs.0)
        if first != .orderedSame { return first == .orderedAscending }
        return lhs.1.localizedStandardCompare(rhs.1) == .orderedAscending
    }

    static func localName(_ browseName: String) -> String {
        browseName.split(separator: ":", maxSplits: 1).last.map(String.init) ?? browseName
    }

    /// Path without the Objects root ("Objects" alone stays).
    static func displayPath(_ path: [String]) -> String {
        path.count > 1 ? path.dropFirst().joined(separator: " › ") : path.joined()
    }

    // Search

    static func filter(_ programs: [Program], query: String) -> [Program] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return programs }
        return programs.filter { program in
            program.name.localizedStandardContains(query)
                || program.parentPath.localizedStandardContains(query)
                || program.methods.contains { $0.displayName.localizedStandardContains(query) }
        }
    }

    static func filter(_ groups: [MethodGroup], query: String) -> [MethodGroup] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return groups }
        return groups.compactMap { group in
            if group.name.localizedStandardContains(query) || group.parentPath.localizedStandardContains(query) {
                return group
            }
            let methods = group.methods.filter { $0.displayName.localizedStandardContains(query) }
            guard !methods.isEmpty else { return nil }
            return MethodGroup(parentId: group.parentId, name: group.name, path: group.path, methods: methods)
        }
    }

    // Program type detection

    /// Classify new object types (ProgramStateMachineType or a subtype).
    func itemsDidChange(service: OPCUAService) {
        self.service = service
        guard classifyTask == nil, service.isConnected, !pendingTypes().isEmpty else { return }
        classifyRun += 1
        let run = classifyRun
        let generation = self.generation
        isClassifying = true
        classifyTask = Task { [weak self] in
            await self?.classify(service: service, generation: generation)
            // Only this run clears the flags; a newer one owns them.
            guard let self, self.classifyRun == run else { return }
            self.classifyTask = nil
            self.isClassifying = false
            self.unclassifiedTypeCount = self.classifyAttempts.count
        }
    }

    /// Checks the types again whose check failed.
    func retryTypeChecks(service: OPCUAService) {
        classifyAttempts = [:]
        unclassifiedTypeCount = 0
        itemsDidChange(service: service)
    }

    private func classify(service: OPCUAService, generation: Int) async {
        while !Task.isCancelled, generation == self.generation {
            let pending = pendingTypes()
            if pending.isEmpty { return }
            var answered = false
            for type in pending {
                if Task.isCancelled || generation != self.generation { return }
                if await classifyType(type, service: service, generation: generation) { answered = true }
            }
            typeRevision += 1
            // Only failures left: try again later instead of spinning.
            if !answered {
                try? await Task.sleep(for: .seconds(5))
            }
            if !service.isConnected { return }
        }
    }

    private func pendingTypes() -> [OPCUANodeId] {
        var seen: Set<String> = []
        var result: [OPCUANodeId] = []
        for item in crawler.items where item.nodeClass == .object {
            guard let type = item.typeDefinition else { continue }
            let key = type.toString()
            if programTypeCache[key] == nil, (classifyAttempts[key] ?? 0) < 3, seen.insert(key).inserted {
                result.append(type)
            }
        }
        return result
    }

    /// Walks the inverse HasSubtype chain until a cached or namespace 0 type.
    /// A failed browse leaves the chain unanswered (retried), never "no program".
    @discardableResult
    private func classifyType(_ type: OPCUANodeId, service: OPCUAService, generation: Int) async -> Bool {
        var chain: [String] = []
        var current: OPCUANodeId? = type
        var result: Bool?
        while let node = current, chain.count < 16 {
            let key = node.toString()
            if let cached = programTypeCache[key] {
                result = cached
                break
            }
            chain.append(key)
            if node.namespaceIndex == 0 {
                result = node == Self.programStateMachineType
                break
            }
            do {
                let supertypes = try await service.browse(node, referenceType: OPCUANodeId(numericId: 45),
                                                          direction: .inverse, includeSubtypes: false)
                current = supertypes.first?.nodeId
                // A type without a supertype ends the chain: not a program.
                if current == nil { result = false }
            } catch {
                current = nil
            }
        }
        if result == nil, chain.count >= 16 { result = false }
        // A reload meanwhile means another server or session: drop the answer.
        guard generation == self.generation else { return false }
        guard let result else {
            let key = type.toString()
            classifyAttempts[key, default: 0] += 1
            return false
        }
        for key in chain {
            programTypeCache[key] = result
            classifyAttempts[key] = nil
        }
        return true
    }

    // Method infos

    func loadMethodInfo(_ item: Item, service: OPCUAService, force: Bool = false) async {
        let key = item.id
        if !force, methodInfos[key] != nil { return }
        guard loadingInfos.insert(key).inserted else { return }
        let generation = self.generation
        defer { loadingInfos.remove(key) }
        do {
            let info = try await service.getMethodInfo(methodId: item.nodeId, objectId: item.parentId)
            guard generation == self.generation else { return }
            methodInfos[key] = info
            methodInfoErrors[key] = nil
        } catch {
            guard generation == self.generation else { return }
            methodInfoErrors[key] = error.localizedDescription
        }
    }

    // Program state

    /// Reads CurrentState (text and Id) and LastTransition (text and
    /// TransitionTime) in one request; on a state change or a new transition
    /// the methods' Executable flags are read again (servers toggle them per state).
    func refreshProgramState(_ program: Program, service: OPCUAService) async {
        // A live watch delivers every change in order; a read here (after a
        // call) could be older than what the watch applied and roll the state
        // back or list a transition twice. The flags may change with the call.
        if liveWatches[program.id, default: 0] > 0 {
            await refreshExecutableFlags(program, service: service)
            return
        }
        let generation = self.generation
        let nodes = await stateNodeIds(of: program, service: service)
        guard generation == self.generation else { return }
        guard !nodes.isEmpty else {
            update(program.id, ProgramState(hasStateVariables: false))
            if program.methods.contains(where: { executableFlags[$0.id] == nil }) {
                await refreshExecutableFlags(program, service: service)
            }
            return
        }
        let slots = [nodes.current, nodes.currentId, nodes.last, nodes.transitionTime]
        let ids = slots.compactMap { $0 }
        do {
            let values = try await service.readValues(of: ids)
            guard generation == self.generation, values.count == ids.count else { return }
            var position = 0
            func next(_ node: OPCUANodeId?) -> OPCUADataValue? {
                guard node != nil else { return nil }
                defer { position += 1 }
                return values[position]
            }
            let previous = programStates[program.id]
            var state = ProgramState()
            state.hasBaseline = true
            state.currentState = next(nodes.current).flatMap(Self.stateText)
            state.currentStateId = next(nodes.currentId).flatMap(Self.nodeIdText)
            state.lastTransition = next(nodes.last).flatMap(Self.stateText)
            state.transitionTime = next(nodes.transitionTime).flatMap(Self.dateValue)
            state.recentTransitions = previous?.recentTransitions ?? []
            let isNewTransition = previous?.hasBaseline == true
                && (state.transitionTime != previous?.transitionTime || state.lastTransition != previous?.lastTransition)
            if isNewTransition, let name = state.lastTransition {
                state.recentTransitions.insert(Transition(name: name, time: state.transitionTime), at: 0)
                if state.recentTransitions.count > Self.transitionHistoryLimit {
                    state.recentTransitions.removeLast(state.recentTransitions.count - Self.transitionHistoryLimit)
                }
            }
            update(program.id, state)
            if previous?.hasBaseline != true || isNewTransition || previous?.currentState != state.currentState
                || previous?.currentStateId != state.currentStateId {
                await refreshExecutableFlags(program, service: service)
            }
        } catch {
            guard generation == self.generation else { return }
            var state = programStates[program.id] ?? ProgramState()
            state.error = error.localizedDescription
            update(program.id, state)
        }
    }

    /// Live state while a program is shown: one read for the baseline, then
    /// CurrentState (+Id) and LastTransition (+TransitionTime) in a hidden
    /// service watch (`watchValues`, every queued value), so two transitions
    /// within one publishing interval are both listed. The watch survives
    /// reconnects (the service re-creates it); when it ends (another
    /// connect, disconnect) or can't be created (no subscription slot left),
    /// this falls back to polling and tries again. Returns when the task is
    /// cancelled (view closed) or the program has no state variables.
    func monitorProgramState(_ program: Program, service: OPCUAService) async {
        while !Task.isCancelled {
            guard service.isConnected else {
                try? await Task.sleep(for: .seconds(1))
                continue
            }
            let generation = self.generation
            await refreshProgramState(program, service: service)
            guard !Task.isCancelled, generation == self.generation else { return }
            guard hasStateVariables(program) else { return }
            let nodes = await stateNodeIds(of: program, service: service)
            let ids = [nodes.current, nodes.currentId, nodes.last, nodes.transitionTime].compactMap { $0 }
            guard !ids.isEmpty else { return }
            do {
                let watch = try await service.watchValues(ids, samplingInterval: 0, queueSize: Self.watchQueueSize)
                guard let watched = Self.watchedNodes(nodes, refused: Set(watch.failedNodes.keys)) else {
                    // A refused node the watch can't do without: poll instead.
                    watch.cancel()
                    throw OPCUAError.monitoringFailed("")
                }
                liveWatches[program.id, default: 0] += 1
                await withTaskCancellationHandler {
                    for await batch in watch.values {
                        guard generation == self.generation else { break }
                        await applyWatchBatch(batch, program: program, nodes: watched, service: service)
                    }
                } onCancel: {
                    watch.cancel()
                }
                liveWatches[program.id, default: 1] -= 1
                if (liveWatches[program.id] ?? 0) <= 0 { liveWatches[program.id] = nil }
                watch.cancel()
                guard generation == self.generation else { return }
                // Ended by a connect or disconnect: wait for a session, then watch again.
                try? await Task.sleep(for: .milliseconds(500))
            } catch {
                // No watch possible right now: poll until the next attempt.
                let retryAt = ContinuousClock.now + Self.watchRetryInterval
                while !Task.isCancelled, service.isConnected, ContinuousClock.now < retryAt {
                    try? await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled, generation == self.generation else { return }
                    await refreshProgramState(program, service: service)
                }
            }
        }
    }

    /// The nodes a watch delivers once the server refused `refused`, or nil
    /// when it can't replace polling: CurrentState, its Id and LastTransition
    /// are needed (the shown state would freeze, or every transition would
    /// keep the old name). Without TransitionTime every change of
    /// LastTransition is one transition, so that node may be missing.
    static func watchedNodes(_ nodes: StateNodes, refused: Set<OPCUANodeId>) -> StateNodes? {
        func isRefused(_ node: OPCUANodeId?) -> Bool { node.map(refused.contains) ?? false }
        if isRefused(nodes.current) || isRefused(nodes.currentId) || isRefused(nodes.last) { return nil }
        var watched = nodes
        if isRefused(nodes.transitionTime) { watched.transitionTime = nil }
        return watched
    }

    /// Values queued per node and publish (the server keeps them while the
    /// state machine changes faster than the publishing interval).
    static let watchQueueSize: UInt32 = 20
    /// Polling between two attempts to create the watch.
    static let watchRetryInterval: Duration = .seconds(15)

    private func applyWatchBatch(_ batch: ValueWatch.Batch, program: Program, nodes: StateNodes,
                                 service: OPCUAService) async {
        let previous = programStates[program.id]
        let state = Self.applying(batch, to: previous, nodes: nodes)
        update(program.id, state)
        // Servers toggle Executable per state.
        if previous?.hasBaseline != true || state.currentState != previous?.currentState
            || state.currentStateId != previous?.currentStateId
            || state.recentTransitions.first != previous?.recentTransitions.first {
            await refreshExecutableFlags(program, service: service)
        }
    }

    /// The state after one watch publish. CurrentState and its Id take the
    /// newest value. Every new TransitionTime is one transition (named by
    /// the LastTransition value queued with it); without a TransitionTime
    /// node every change of LastTransition is one. The values the server
    /// sends when the watch starts (or after a reconnect) repeat the known
    /// transition and are not listed again. Without a baseline the batch
    /// only becomes the baseline.
    static func applying(_ batch: ValueWatch.Batch, to previous: ProgramState?, nodes: StateNodes) -> ProgramState {
        var state = previous ?? ProgramState()
        let hadBaseline = state.hasBaseline
        state.hasStateVariables = true
        state.error = nil
        if let node = nodes.current, let value = batch[node]?.last {
            state.currentState = stateText(value)
        }
        if let node = nodes.currentId, let value = batch[node]?.last {
            state.currentStateId = nodeIdText(value)
        }
        let names = nodes.last.flatMap { batch[$0] }?.compactMap(stateText) ?? []
        if let timeNode = nodes.transitionTime {
            let times = batch[timeNode]?.compactMap(dateValue) ?? []
            if times.isEmpty {
                if let name = names.last, name != state.lastTransition {
                    if state.awaitsTransitionName, !state.recentTransitions.isEmpty {
                        // The time came first and was listed with the old name.
                        state.recentTransitions[0] = Transition(name: name, time: state.recentTransitions[0].time)
                        state.awaitsTransitionName = false
                    } else {
                        state.awaitsTransitionTime = true
                    }
                    state.lastTransition = name
                }
            } else {
                for (index, time) in times.enumerated() {
                    // Paired by position when both queued the same number of values.
                    let queuedName: String? = names.count == times.count ? names[index] : names.last
                    let name = queuedName ?? state.lastTransition
                    let isKnown = time == state.transitionTime || state.recentTransitions.contains { $0.time == time }
                    if hadBaseline, !isKnown, let name {
                        insert(Transition(name: name, time: time), into: &state.recentTransitions)
                        state.awaitsTransitionName = queuedName == nil && !state.awaitsTransitionTime
                        state.awaitsTransitionTime = false
                    }
                    if state.transitionTime.map({ time >= $0 }) ?? true {
                        state.transitionTime = time
                        if let name { state.lastTransition = name }
                    }
                }
            }
        } else {
            for name in names where name != state.lastTransition {
                if hadBaseline { insert(Transition(name: name, time: nil), into: &state.recentTransitions) }
                state.lastTransition = name
            }
        }
        state.hasBaseline = true
        return state
    }

    /// Newest first by time (a transition read meanwhile can be newer), capped.
    private static func insert(_ transition: Transition, into list: inout [Transition]) {
        var position = 0
        if let time = transition.time {
            position = list.firstIndex { ($0.time ?? .distantPast) < time } ?? list.count
        }
        list.insert(transition, at: position)
        if list.count > transitionHistoryLimit {
            list.removeLast(list.count - transitionHistoryLimit)
        }
    }

    func hasStateVariables(_ program: Program) -> Bool {
        programStates[program.id]?.hasStateVariables ?? true
    }

    private func update(_ id: String, _ state: ProgramState) {
        if programStates[id] != state { programStates[id] = state }
    }

    private func stateNodeIds(of program: Program, service: OPCUAService) async -> StateNodes {
        if let cached = stateNodes[program.id] { return cached }
        var nodes = StateNodes(current: program.currentStateId, last: program.lastTransitionId)
        var complete = true
        // The crawl may not have reached them (depth limit).
        if nodes.current == nil || nodes.last == nil {
            if let children = try? await service.browseChildren(of: program.object.nodeId) {
                for child in children where child.nodeClass == .variable {
                    switch Self.localName(child.browseName) {
                    case "CurrentState": nodes.current = nodes.current ?? child.nodeId
                    case "LastTransition": nodes.last = nodes.last ?? child.nodeId
                    default: break
                    }
                }
            } else {
                complete = false
            }
        }
        // Id of the state and time of the transition (properties).
        if let current = nodes.current {
            if let children = try? await service.browseChildren(of: current) {
                nodes.currentId = children.first { Self.localName($0.browseName) == "Id" }?.nodeId
            } else {
                complete = false
            }
        }
        if let last = nodes.last {
            if let children = try? await service.browseChildren(of: last) {
                nodes.transitionTime = children.first { Self.localName($0.browseName) == "TransitionTime" }?.nodeId
            } else {
                complete = false
            }
        }
        // A failed browse is tried again on the next refresh.
        if complete { stateNodes[program.id] = nodes }
        return nodes
    }

    private static func stateText(_ value: OPCUADataValue) -> String? {
        guard value.status.isGood else { return nil }
        let text = value.value.typedValue.resolved.plainText
        return text.isEmpty ? nil : text
    }

    private static func nodeIdText(_ value: OPCUADataValue) -> String? {
        guard value.status.isGood, case .nodeId(let id) = value.value.typedValue, id != "i=0" else { return nil }
        return id
    }

    private static func dateValue(_ value: OPCUADataValue) -> Date? {
        guard value.status.isGood, case .dateTime(let date) = value.value.typedValue else { return nil }
        return date
    }

    /// Executable and UserExecutable of every method in one Read request.
    func refreshExecutableFlags(_ program: Program, service: OPCUAService) async {
        let generation = self.generation
        let methods = program.methods
        guard !methods.isEmpty,
              let rows = try? await service.readAttributes([21, 22], of: methods.map(\.nodeId)),
              generation == self.generation else { return }
        for (method, row) in zip(methods, rows) where row.count == 2 {
            guard case .boolean(let e) = row[0].value.typedValue,
                  case .boolean(let u) = row[1].value.typedValue else { continue }
            let flags = ExecutableFlags(executable: e, userExecutable: u)
            if executableFlags[method.id] != flags { executableFlags[method.id] = flags }
        }
    }
}
