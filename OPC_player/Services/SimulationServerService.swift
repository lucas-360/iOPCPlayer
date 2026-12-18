//
//  SimulationServerService.swift
//  OPC_player
//
//  Drives the embedded OPC UA simulation server: loads a modeled NodeSet into
//  a live UA_Server and exposes start/stop, status, settings and diagnostics
//  to the UI, so the user can connect the app's own client against their
//  model to test it.
//
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Observation
import Synchronization
import os

/// Where the model in the server came from.
nonisolated struct SimLoadedModelInfo: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case editor
        case file(URL)
        case demo
    }

    let name: String
    let source: Source
    let nodeCount: Int
    let loadedAt: Date
    let fingerprint: UInt64
}

/// How the server's model relates to the model open in the editor.
nonisolated enum SimModelStatus: Equatable, Sendable {
    case nothingLoaded
    /// The server holds exactly the editor's model.
    case current
    /// The server holds the editor's model, but it was edited since.
    case editorChanged
    /// The server holds a file / demo / another model than the editor's.
    case otherModel
}

/// Why the server did not start.
nonisolated enum SimStartFailure: Equatable, Sendable {
    case portInUse(Int)
    case permissionDenied(Int)
    case certificate
    case remoteAccessNeedsSecurity
    case loginNeedsPassword
    case other(String)

    var localizedMessage: String {
        switch self {
        case .portInUse(let port):
            return String(localized: "Port \(port) is already used by another server on this Mac. Choose another port or use the next free one.")
        case .permissionDenied(let port):
            return String(localized: "macOS did not allow the simulation server to listen on port \(port).")
        case .certificate:
            return String(localized: "The server certificate could not be created, so encryption is unavailable.")
        case .remoteAccessNeedsSecurity:
            return String(localized: "Access from the local network requires encryption and a user login with a password.")
        case .loginNeedsPassword:
            return String(localized: "Enter a password for the login user, or turn off “Require user login”.")
        case .other(let detail):
            return String(localized: "The simulation server could not start: \(detail)")
        }
    }
}

/// One endpoint the running server offers.
nonisolated struct SimServerEndpoint: Hashable, Sendable {
    let securityPolicyUri: String
    let securityMode: UInt8
    let userTokenTypes: [Int]

    var policyName: String {
        securityPolicyUri.components(separatedBy: "#").last ?? securityPolicyUri
    }

    var modeName: String {
        switch securityMode {
        case 2: return String(localized: "Sign")
        case 3: return String(localized: "Sign & Encrypt")
        default: return String(localized: "None")
        }
    }

    var tokenNames: String {
        userTokenTypes.map { type in
            switch type {
            case 0: return String(localized: "Anonymous")
            case 1: return String(localized: "User name")
            case 2: return String(localized: "Certificate")
            default: return String(localized: "Token \(type)")
            }
        }.joined(separator: ", ")
    }
}

/// PublisherId type of a UADP writer / reader.
nonisolated enum SimPublisherIdKind: Int, CaseIterable, Identifiable, Sendable {
    case byte = 0, uint16, uint32, uint64, string

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .byte: return "Byte"
        case .uint16: return "UInt16"
        case .uint32: return "UInt32"
        case .uint64: return "UInt64"
        case .string: return "String"
        }
    }
}

/// PubSub identifiers as edited in the UI.
nonisolated struct SimPubSubIdentifiers: Equatable, Sendable, Codable {
    var kindRaw: Int = SimPublisherIdKind.uint16.rawValue
    var publisherId: String = "2234"
    var writerGroupId: Int = 100
    var dataSetWriterId: Int = 62541

    var kind: SimPublisherIdKind {
        get { SimPublisherIdKind(rawValue: kindRaw) ?? .uint16 }
        set { kindRaw = newValue.rawValue }
    }

    /// nil when a numeric id does not fit its type or the group ids are out of range.
    var validationError: String? {
        guard (0...Int(UInt16.max)).contains(writerGroupId), (0...Int(UInt16.max)).contains(dataSetWriterId) else {
            return String(localized: "WriterGroupId and DataSetWriterId must be between 0 and 65535.")
        }
        let text = publisherId.trimmingCharacters(in: .whitespaces)
        switch kind {
        case .string:
            return text.isEmpty ? String(localized: "Enter a PublisherId.") : nil
        case .byte:
            return UInt8(text) == nil ? String(localized: "The PublisherId must be a number from 0 to 255.") : nil
        case .uint16:
            return UInt16(text) == nil ? String(localized: "The PublisherId must be a number from 0 to 65535.") : nil
        case .uint32:
            return UInt32(text) == nil ? String(localized: "The PublisherId must be a 32-bit unsigned number.") : nil
        case .uint64:
            return UInt64(text) == nil ? String(localized: "The PublisherId must be a 64-bit unsigned number.") : nil
        }
    }

    func bridged() -> OPCServerPubSubIdentifiers {
        let ids = OPCServerPubSubIdentifiers()
        ids.publisherIdKind = OPCServerPublisherIdKind(rawValue: kind.rawValue) ?? .uInt16
        let text = publisherId.trimmingCharacters(in: .whitespaces)
        ids.numericPublisherId = UInt64(text) ?? 0
        ids.stringPublisherId = text
        ids.writerGroupId = UInt16(clamping: writerGroupId)
        ids.dataSetWriterId = UInt16(clamping: dataSetWriterId)
        return ids
    }
}

/// A client the running server dials (reverse connect, Part 6 §7.1.3).
nonisolated struct SimReverseConnectTarget: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        /// The server dials and redials until the target is removed or the server stops.
        case active(handle: UInt64)
        /// The server refused the target; listed so the user sees why.
        case failed(String)
    }

    let id: UUID
    let url: String
    let state: State

    init(id: UUID = UUID(), url: String, state: State) {
        self.id = id
        self.url = url
        self.state = state
    }

    /// Bridge handle of an active target.
    var handle: UInt64? {
        if case .active(let handle) = state { return handle }
        return nil
    }

    var lastError: String? {
        if case .failed(let message) = state { return message }
        return nil
    }
}

@Observable
@MainActor
final class SimulationServerService {
    static let shared = SimulationServerService()

    // Status

    private(set) var isRunning = false
    private(set) var endpointURL = "opc.tcp://localhost:4840"
    /// Nodes of the loaded model: queued before the first start, afterwards
    /// the nodes the server actually accepted.
    private(set) var loadedNodeCount = 0
    /// Nodes in the loaded model (accepted + rejected).
    private(set) var modelNodeCount = 0
    private(set) var failedNodeCount = 0
    private(set) var failedReferenceCount = 0
    /// Everything the planner or the server could not load, for the details sheet.
    private(set) var loadFailures: [SimServerLoadFailure] = []
    /// Model-level notes: missing namespaces, unknown DataTypes, cycles.
    private(set) var loadWarnings: [String] = []
    private(set) var lastError: String?
    private(set) var startFailure: SimStartFailure?
    /// True while any bridge mutation (load / start / stop / toggle reconcile)
    /// runs or waits. All of them are serialized through one FIFO gate.
    private(set) var isBusy = false
    /// Progress of a running model load (operations done / total).
    private(set) var loadProgress: (done: Int, total: Int)?
    private(set) var isLoading = false
    private(set) var loadedModel: SimLoadedModelInfo?
    private(set) var endpoints: [SimServerEndpoint] = []
    private(set) var remoteEndpointURLs: [String] = []
    private(set) var namespaceArray: [String] = []
    private(set) var serverLog: [String] = []
    private(set) var pausedVariableCount = 0
    private(set) var subscriberReceivedCount: UInt64 = 0
    private(set) var isPublishing = false
    private(set) var isSubscribing = false
    /// Name of the last NodeSet file loaded (reload offered in the UI).
    private(set) var lastFileName: String?
    /// Clients the running server dials. Bridge handles belong to the running
    /// instance, so the list is emptied whenever it stops (also for the
    /// restart of a model load) and never persisted.
    private(set) var reverseConnectTargets: [SimReverseConnectTarget] = []
    /// Why the last addReverseConnect listed nothing (invalid URL, server
    /// stopped, client already dialed).
    private(set) var reverseConnectError: String?

    // Settings (persisted)

    var port: Int = 4840 {
        didSet { defaults.set(port, forKey: Keys.port) }
    }

    /// Drive scalar numeric/bool variables so subscriptions show live changes.
    /// The observers only record the desired state; the blocking bridge calls
    /// run off the MainActor (see applyToggles).
    var simulateValues: Bool = true {
        didSet { defaults.set(simulateValues, forKey: Keys.simulateValues); scheduleToggleApply() }
    }
    /// Fire periodic events on the Server node and cycle modeled alarms.
    var simulateEvents: Bool = false {
        didSet { defaults.set(simulateEvents, forKey: Keys.simulateEvents); scheduleToggleApply() }
    }
    /// Event type and source (model NodeIds) of the simulated periodic event;
    /// empty = BaseEventType on the Server object. Per model, so not persisted.
    var simEventType: String = "" {
        didSet { if simEventType != oldValue { scheduleToggleApply() } }
    }
    var simEventSource: String = "" {
        didSet { if simEventSource != oldValue { scheduleToggleApply() } }
    }
    /// Event types and sources the loaded model offers.
    private(set) var eventTypeChoices: [SimNodeChoice] = []
    private(set) var eventSourceChoices: [SimNodeChoice] = []

    /// Simulation tick in milliseconds.
    var simulationInterval: Double = 1000 {
        didSet {
            let clamped = Self.clampedTick(simulationInterval)
            if clamped != simulationInterval { simulationInterval = clamped; return }
            defaults.set(simulationInterval, forKey: Keys.simulationInterval)
            scheduleToggleApply()
        }
    }

    /// PubSub parameters (applied when publishing is enabled).
    var pubInterval: Double = 1000 {           // ms
        didSet {
            let clamped = Self.clampedInterval(pubInterval)
            if clamped != pubInterval { pubInterval = clamped; return }
            defaults.set(pubInterval, forKey: Keys.pubInterval)
        }
    }
    var pubMulticastUrl: String = SimulationServerService.defaultMulticastUrl {
        didSet { defaults.set(pubMulticastUrl, forKey: Keys.pubUrl) }
    }
    var publisherIds = SimPubSubIdentifiers() {
        didSet { persist(publisherIds, Keys.publisherIds) }
    }
    /// Subscriber URL; loopback receives the app's own publisher, otherwise
    /// an external publisher described by `subscriberIds` + `subscriberFields`.
    var subMulticastUrl: String = SimulationServerService.defaultMulticastUrl {
        didSet { defaults.set(subMulticastUrl, forKey: Keys.subUrl) }
    }
    var subscribeExternal: Bool = false {
        didSet { defaults.set(subscribeExternal, forKey: Keys.subscribeExternal) }
    }
    var subscriberIds = SimPubSubIdentifiers() {
        didSet { persist(subscriberIds, Keys.subscriberIds) }
    }
    /// "Name:Type, …" of an external DataSet, e.g. "Temperature:Float, Running:Boolean".
    var subscriberFields: String = "" {
        didSet { defaults.set(subscriberFields, forKey: Keys.subscriberFields) }
    }

    /// Publish the simulated variables as a UADP DataSet over UDP multicast.
    /// Desired state, never persisted (no unasked multicast after a relaunch).
    var publishViaPubSub: Bool = false {
        didSet {
            guard publishViaPubSub != oldValue else { return }
            scheduleToggleApply()
        }
    }
    /// Receive a DataSet and mirror its fields into a "PubSubSubscribed" folder.
    var subscribeViaPubSub: Bool = false {
        didSet {
            guard subscribeViaPubSub != oldValue else { return }
            scheduleToggleApply()
        }
    }

    // Security (applied on the next start)

    var enableEncryption: Bool = false {
        didSet { defaults.set(enableEncryption, forKey: Keys.encryption) }
    }
    var allowNoneEndpoint: Bool = true {
        didSet { defaults.set(allowNoneEndpoint, forKey: Keys.allowNone) }
    }
    var requireLogin: Bool = false {
        didSet { defaults.set(requireLogin, forKey: Keys.requireLogin) }
    }
    var loginUsername: String = "tester" {
        didSet { defaults.set(loginUsername, forKey: Keys.username) }
    }
    /// Kept in the Keychain (saved on start), never in UserDefaults.
    var loginPassword: String = ""
    var acceptAllClientCertificates: Bool = false {
        didSet { defaults.set(acceptAllClientCertificates, forKey: Keys.acceptAll) }
    }
    /// Listen on all interfaces. Opt-in per session, never persisted.
    var allowRemoteAccess: Bool = false

    nonisolated static let pubIntervalRange: ClosedRange<Double> = 10...60_000
    nonisolated static let tickRange: ClosedRange<Double> = 100...10_000
    nonisolated static let portRange: ClosedRange<Int> = 1024...65535
    nonisolated static let defaultMulticastUrl = "opc.udp://224.0.0.22:4840/"
    /// Where the connection dialog listens in Reverse Connect mode by default.
    static let defaultReverseConnectURL = "opc.tcp://localhost:\(ConnectionViewModel.ReverseSettings.defaultPort)"

    @ObservationIgnored private let server = OPCUASimulationServer()
    @ObservationIgnored private let defaults: UserDefaults
    /// False in tests: the login password is not written to the Keychain.
    @ObservationIgnored private let persistsSecrets: Bool
    @ObservationIgnored private let logger = Logger(subsystem: "com.LucasAapps.iOPCPlayer", category: "simserver")

    // FIFO gate serializing every bridge mutation. MainActor-isolated state.
    @ObservationIgnored private var gateHeld = false
    @ObservationIgnored private var gateWaiters: [CheckedContinuation<Void, Never>] = []

    // Toggle reconciliation. The didSet observers only record the desired state
    // and kick applyToggles(); a dirty-flag loop guarantees the last desired
    // state wins without losing intermediate flips.
    @ObservationIgnored private var isApplyingToggles = false
    @ObservationIgnored private var togglesDirty = false
    // Failures already surfaced for the current model, to avoid repeating the
    // same toast after a start that did not rebuild the server.
    @ObservationIgnored private var reportedFailures: [String] = []
    @ObservationIgnored private let loadCancel = SimCancelFlag()
    @ObservationIgnored private var lastFileBookmark: Data?
    @ObservationIgnored private var lastLogGeneration: UInt64 = .max

    private enum Keys {
        static let port = "simServer.port"
        static let simulateValues = "simServer.simulateValues"
        static let simulateEvents = "simServer.simulateEvents"
        static let simulationInterval = "simServer.simulationInterval"
        static let pubInterval = "simServer.pubInterval"
        static let pubUrl = "simServer.pubUrl"
        static let subUrl = "simServer.subUrl"
        static let publisherIds = "simServer.publisherIds"
        static let subscriberIds = "simServer.subscriberIds"
        static let subscribeExternal = "simServer.subscribeExternal"
        static let subscriberFields = "simServer.subscriberFields"
        static let encryption = "simServer.encryption"
        static let allowNone = "simServer.allowNoneEndpoint"
        static let requireLogin = "simServer.requireLogin"
        static let username = "simServer.username"
        static let acceptAll = "simServer.acceptAllClientCertificates"
        static let lastFileBookmark = "simServer.lastFileBookmark"
        static let lastFileName = "simServer.lastFileName"
    }

    /// Keychain "server URL" under which the login password is stored.
    nonisolated static let keychainAccount = "iopcplayer-simulation-server"

    /// `defaults` and `persistsSecrets` are replaceable so tests do not touch
    /// the user's settings or Keychain.
    init(defaults: UserDefaults = .standard, persistsSecrets: Bool = true) {
        self.defaults = defaults
        self.persistsSecrets = persistsSecrets
        // Observers do not fire in init; values are validated like user input.
        if let stored = defaults.object(forKey: Keys.port) as? Int, Self.portRange.contains(stored) { port = stored }
        if defaults.object(forKey: Keys.simulateValues) != nil { simulateValues = defaults.bool(forKey: Keys.simulateValues) }
        simulateEvents = defaults.bool(forKey: Keys.simulateEvents)
        if let tick = defaults.object(forKey: Keys.simulationInterval) as? Double { simulationInterval = Self.clampedTick(tick) }
        if let interval = defaults.object(forKey: Keys.pubInterval) as? Double { pubInterval = Self.clampedInterval(interval) }
        if let url = defaults.string(forKey: Keys.pubUrl), !url.isEmpty { pubMulticastUrl = url }
        if let url = defaults.string(forKey: Keys.subUrl), !url.isEmpty { subMulticastUrl = url }
        if let ids: SimPubSubIdentifiers = Self.decode(defaults.data(forKey: Keys.publisherIds)) { publisherIds = ids }
        if let ids: SimPubSubIdentifiers = Self.decode(defaults.data(forKey: Keys.subscriberIds)) { subscriberIds = ids }
        subscribeExternal = defaults.bool(forKey: Keys.subscribeExternal)
        subscriberFields = defaults.string(forKey: Keys.subscriberFields) ?? ""
        enableEncryption = defaults.bool(forKey: Keys.encryption)
        if defaults.object(forKey: Keys.allowNone) != nil { allowNoneEndpoint = defaults.bool(forKey: Keys.allowNone) }
        requireLogin = defaults.bool(forKey: Keys.requireLogin)
        if let user = defaults.string(forKey: Keys.username), !user.isEmpty { loginUsername = user }
        acceptAllClientCertificates = defaults.bool(forKey: Keys.acceptAll)
        lastFileBookmark = defaults.data(forKey: Keys.lastFileBookmark)
        lastFileName = defaults.string(forKey: Keys.lastFileName)
        if requireLogin && persistsSecrets {
            loginPassword = (try? KeychainService.shared.loadPassword(for: Self.keychainAccount,
                                                                       username: loginUsername)) ?? ""
        }
        endpointURL = "opc.tcp://localhost:\(port)"

        server.setApplicationName("iOPCPlayer Simulation Server")
        server.setSimulateValues(simulateValues)
        server.setSimulateEvents(simulateEvents)
        server.setSimulationInterval(UInt32(simulationInterval))
    }

    private func persist<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    private static func decode<T: Decodable>(_ data: Data?) -> T? {
        data.flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    // Serialization

    private func acquireBridge() async {
        isBusy = true
        if !gateHeld {
            gateHeld = true
            return
        }
        await withCheckedContinuation { gateWaiters.append($0) }
        // Ownership was handed over by releaseBridge(); gateHeld stays true.
    }

    private func releaseBridge() {
        if gateWaiters.isEmpty {
            gateHeld = false
            isBusy = false
        } else {
            gateWaiters.removeFirst().resume()
        }
    }

    // Model

    /// Load a modeled NodeSet, replacing the previous model. The model is
    /// copied on the MainActor; planning (order, placement, values) and the
    /// chunked bridge load run off the main thread with progress and
    /// cancellation. Before the first start the bridge only queues the model.
    @discardableResult
    func load(_ nodeSet: EditableNodeSet, source: SimLoadedModelInfo.Source = .editor,
              name: String? = nil) async -> Bool {
        let snapshot = SimModelSnapshot(nodeSet)
        return await load(snapshot: snapshot, source: source, name: name ?? nodeSet.name)
    }

    @discardableResult
    func load(snapshot: SimModelSnapshot, source: SimLoadedModelInfo.Source, name: String) async -> Bool {
        loadCancel.reset()
        isLoading = true
        loadProgress = (0, max(1, snapshot.nodes.count))
        defer {
            isLoading = false
            loadProgress = nil
        }

        await acquireBridge()
        defer { releaseBridge() }
        lastError = nil
        startFailure = nil
        reportedFailures = []

        // Namespace 1 is the instance's ApplicationUri; a running server with
        // another one restarts so the NodeIds in the client match the editor.
        let restartPort: UInt16? = {
            guard isRunning, namespaceArray.count > 1, snapshot.namespaceUris.count > 1,
                  namespaceArray[1] != snapshot.namespaceUris[1] else { return nil }
            return UInt16(clamping: port)
        }()

        let server = self.server
        let cancel = loadCancel
        let sink = SimProgressSink { [weak self] done, total in
            Task { @MainActor in
                guard let self, self.isLoading else { return }
                self.loadProgress = (done, total)
            }
        }
        let outcome = await Task.detached(priority: .userInitiated) { () -> SimLoadOutcome in
            let plan = SimModelPlanner.plan(snapshot)
            // Cancelled while planning: the server still holds the previous model.
            if cancel.isSet { return SimLoadOutcome(plan: plan, cancelled: true, keptPrevious: true, error: nil,
                                                    restartFailure: nil, fingerprint: 0,
                                                    state: Self.snapshot(of: server)) }
            if restartPort != nil { server.stop() }
            let descriptors = plan.nodes.map(Self.descriptor)
            let references = plan.references.map(Self.referenceDescriptor)
            var cancelled = false
            var failure: String?
            do {
                try server.loadModel(withNodes: descriptors, references: references,
                                     namespaces: plan.namespaces) { done, total in
                    // The bridge resets its flag when the load begins; a cancel
                    // that raced with that is re-applied at the next chunk.
                    if cancel.isSet { server.cancelLoad() }
                    sink.report(done, total)
                }
            } catch {
                if (error as NSError).code == Self.cancelledStatus { cancelled = true }
                else { failure = error.localizedDescription }
            }
            var restartFailure: SimStartFailure?
            if let restartPort, !cancelled {
                do {
                    try server.start(onPort: restartPort)
                } catch {
                    restartFailure = Self.startFailure(for: error, kind: server.lastStartFailure,
                                                       port: Int(restartPort))
                }
            }
            let choices = SimModelPlanner.eventChoices(plan)
            return SimLoadOutcome(plan: plan, cancelled: cancelled, keptPrevious: false, error: failure,
                                  restartFailure: restartFailure, eventTypes: choices.types,
                                  eventSources: choices.sources, stoppedServer: restartPort != nil,
                                  fingerprint: snapshot.fingerprint, state: Self.snapshot(of: server))
        }.value

        apply(outcome.state)
        // The restart dropped the reverse connects of the old instance.
        if outcome.stoppedServer { clearReverseConnects() }
        if let restartFailure = outcome.restartFailure {
            startFailure = restartFailure
            lastError = restartFailure.localizedMessage
            logger.error("Sim server restart after load failed: \(restartFailure.localizedMessage, privacy: .public)")
        }

        if outcome.cancelled && outcome.keptPrevious {
            ToastManager.postInfo(String(localized: "Model load cancelled"),
                                  message: String(localized: "The simulation server keeps its previous model."))
            return false
        }
        if outcome.cancelled {
            loadedModel = nil
            modelNodeCount = 0
            loadWarnings = []
            reportedFailures = []
            loadFailures = []
            failedNodeCount = 0
            failedReferenceCount = 0
            setEventChoices(types: [], sources: [])
            ToastManager.postInfo(String(localized: "Model load cancelled"),
                                  message: String(localized: "The simulation server holds no model now."))
            return false
        }
        if let failure = outcome.error {
            lastError = failure
            loadedModel = nil
            return false
        }
        // Warnings describe the loaded model, so only a completed load sets them.
        loadWarnings = outcome.plan.missingNamespaces.map {
            String(localized: "The model depends on \($0), which is not loaded. References into it are rejected.")
        }
        for warning in outcome.plan.warnings { logger.warning("Sim model: \(warning, privacy: .public)") }
        modelNodeCount = outcome.plan.nodes.count
        setEventChoices(types: outcome.eventTypes, sources: outcome.eventSources)
        mergeFailures(plan: outcome.plan.failures, server: outcome.state.failures, snapshot: snapshot)
        loadedModel = SimLoadedModelInfo(name: name, source: source, nodeCount: outcome.plan.nodes.count,
                                         loadedAt: Date(), fingerprint: outcome.fingerprint)
        logger.info("Loaded \(outcome.plan.nodes.count, privacy: .public) nodes, \(outcome.plan.references.count, privacy: .public) references into the sim server")
        reportFailures()
        scheduleToggleApply()
        return true
    }

    /// A selection the new model does not offer falls back to the default.
    private func setEventChoices(types: [SimNodeChoice], sources: [SimNodeChoice]) {
        eventTypeChoices = types
        eventSourceChoices = sources
        if !simEventType.isEmpty, !types.contains(where: { $0.nodeId == simEventType }) { simEventType = "" }
        if !simEventSource.isEmpty, !sources.contains(where: { $0.nodeId == simEventSource }) { simEventSource = "" }
    }

    /// Abort a running load. The server is left without a model.
    func cancelLoad() {
        loadCancel.set()
        server.cancelLoad()
    }

    /// Parse and load a NodeSet file; remembers it for "Reload".
    @discardableResult
    func loadFile(at url: URL) async -> Bool {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let parsed = try await NodeSetParser().parse(fileURL: url)
            let editable = EditableNodeSet.imported(from: parsed)
            let name = url.deletingPathExtension().lastPathComponent
            rememberFile(url, name: name)
            return await load(editable, source: .file(url), name: name)
        } catch {
            ToastManager.postError(String(localized: "toast.importFailed"), message: error.localizedDescription)
            return false
        }
    }

    /// Reload the last NodeSet file, if it is still reachable.
    @discardableResult
    func reloadLastFile() async -> Bool {
        guard let bookmark = lastFileBookmark else { return false }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope],
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else {
            ToastManager.postWarning(String(localized: "File not available"),
                                     message: String(localized: "Open the NodeSet file again with “Load from File…”."))
            return false
        }
        return await loadFile(at: url)
    }

    var canReloadLastFile: Bool { lastFileBookmark != nil }

    private func rememberFile(_ url: URL, name: String) {
        // Needs the app-scoped bookmark entitlement; without it only the name is kept.
        lastFileBookmark = try? url.bookmarkData(options: [.withSecurityScope],
                                                 includingResourceValuesForKeys: nil, relativeTo: nil)
        lastFileName = name
        defaults.set(lastFileBookmark, forKey: Keys.lastFileBookmark)
        defaults.set(name, forKey: Keys.lastFileName)
    }

    /// Relation of the loaded model to the editor's model.
    nonisolated static func modelStatus(loaded: SimLoadedModelInfo?, editorName: String?,
                            editorFingerprint: UInt64?) -> SimModelStatus {
        guard let loaded else { return .nothingLoaded }
        guard loaded.source == .editor, let editorName, loaded.name == editorName else { return .otherModel }
        guard let editorFingerprint else { return .current }
        return editorFingerprint == loaded.fingerprint ? .current : .editorChanged
    }

    /// Start, loading the editor's model first when the server holds nothing.
    func startLoadingIfNeeded(_ nodeSet: EditableNodeSet?, name: String?) async {
        if loadedModel == nil, loadedNodeCount == 0, let nodeSet {
            await load(nodeSet, source: .editor, name: name)
        }
        await start()
    }

    // Lifecycle

    func start() async {
        await acquireBridge()
        defer { releaseBridge() }
        guard !isRunning else { return }

        // UInt16(port) would trap above 65535; privileged ports are refused anyway.
        let safePort = min(max(port, Self.portRange.lowerBound), Self.portRange.upperBound)
        if safePort != port { port = safePort }

        if let refusal = Self.securityRefusal(requireLogin: requireLogin, password: loginPassword,
                                              allowRemote: allowRemoteAccess, encryption: enableEncryption) {
            startFailure = refusal
            lastError = refusal.localizedMessage
            return
        }
        if requireLogin && !loginPassword.isEmpty && persistsSecrets {
            try? KeychainService.shared.savePassword(loginPassword, for: Self.keychainAccount, username: loginUsername)
        }
        let security = SimSecuritySettings(
            enableEncryption: enableEncryption,
            allowNoneEndpoint: allowNoneEndpoint || !enableEncryption,
            allowAnonymous: !requireLogin && !allowRemoteAccess,
            users: requireLogin && !loginPassword.isEmpty ? [loginUsername: loginPassword] : [:],
            allowRemote: allowRemoteAccess,
            acceptAllClientCertificates: acceptAllClientCertificates
        )

        // Building binds the socket, creates certificates and spawns the
        // worker — all blocking. Run it off the MainActor.
        let server = self.server
        let result = await Task.detached(priority: .userInitiated) { () -> (SimServerState, SimStartFailure?) in
            server.setSecurityConfiguration(security.bridged())
            do {
                try server.start(onPort: UInt16(safePort))
                return (Self.snapshot(of: server), nil)
            } catch {
                return (Self.snapshot(of: server),
                        Self.startFailure(for: error, kind: server.lastStartFailure, port: safePort))
            }
        }.value

        apply(result.0)
        startFailure = result.1
        if let failure = result.1 {
            lastError = failure.localizedMessage
            logger.error("Sim server start failed: \(failure.localizedMessage, privacy: .public)")
        } else {
            lastError = nil
            mergeFailures(plan: [], server: result.0.failures, snapshot: nil)
            reportFailures()
        }
        // Re-apply desired PubSub toggles on the fresh server.
        scheduleToggleApply()
    }

    /// Why the current security settings keep the server from starting.
    var startBlocker: SimStartFailure? {
        Self.securityRefusal(requireLogin: requireLogin, password: loginPassword,
                             allowRemote: allowRemoteAccess, encryption: enableEncryption)
    }

    /// Settings the server must not start with. Without users the server
    /// would fall back to anonymous sessions, contradicting "Require user login".
    nonisolated static func securityRefusal(requireLogin: Bool, password: String, allowRemote: Bool,
                                            encryption: Bool) -> SimStartFailure? {
        if requireLogin && password.isEmpty { return .loginNeedsPassword }
        if allowRemote && !(encryption && requireLogin) { return .remoteAccessNeedsSecurity }
        return nil
    }

    nonisolated static func startFailure(for error: any Error, kind: OPCServerStartFailure, port: Int) -> SimStartFailure {
        switch kind {
        case .portInUse: return .portInUse(port)
        case .permissionDenied: return .permissionDenied(port)
        case .certificate: return .certificate
        default: return .other(error.localizedDescription)
        }
    }

    /// Pick the next port nobody listens on and start there.
    func startOnNextFreePort() async {
        let from = UInt16(clamping: min(port + 1, Self.portRange.upperBound))
        let to = UInt16(clamping: min(port + 50, Self.portRange.upperBound))
        let free = await Task.detached { OPCUASimulationServer.firstFreePort(from: from, to: to) }.value
        guard free != 0 else {
            lastError = String(localized: "No free port found between \(from) and \(to).")
            return
        }
        port = Int(free)
        await start()
    }

    func stop() async {
        if isLoading { cancelLoad() }
        await acquireBridge()
        defer { releaseBridge() }
        guard isRunning else { return }

        // stop() tears PubSub down and joins the worker thread — blocking.
        let server = self.server
        let state = await Task.detached(priority: .userInitiated) { () -> SimServerState in
            server.stop()
            return Self.snapshot(of: server)
        }.value
        apply(state)
    }

    /// Variables a client wrote keep their value; this lets them move again.
    func resumeSimulation() async {
        let server = self.server
        await Task.detached { server.resumeSimulation() }.value
        pausedVariableCount = 0
    }

    // Reverse connect

    /// Let the running server dial a client that waits for it. An invalid
    /// URL, a stopped server or a client the server already dials list
    /// nothing and set `reverseConnectError`; a target the server refuses is
    /// listed with its error.
    @discardableResult
    func addReverseConnect(url: String) async -> SimReverseConnectTarget? {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        reverseConnectError = nil
        if let problem = Self.reverseConnectProblem(in: trimmed) {
            reverseConnectError = problem
            return nil
        }
        await acquireBridge()
        defer { releaseBridge() }
        // Checked inside the gate: a stop requested earlier has run by now.
        guard isRunning else {
            reverseConnectError = String(localized: "Start the server first.")
            return nil
        }
        let key = ConnectionProfile.normalizedURL(trimmed)
        guard !reverseConnectTargets.contains(where: { $0.handle != nil && ConnectionProfile.normalizedURL($0.url) == key }) else {
            reverseConnectError = String(localized: "The server already dials this client.")
            return nil
        }

        // The bridge waits for the server loop: off the MainActor.
        let server = self.server
        let result = await Task.detached(priority: .userInitiated) { () -> Result<UInt64, any Error> in
            Result { try server.addReverseConnect(to: trimmed) }
        }.value

        // A new attempt replaces an earlier refusal of the same client.
        reverseConnectTargets.removeAll { $0.handle == nil && ConnectionProfile.normalizedURL($0.url) == key }
        let target: SimReverseConnectTarget
        switch result {
        case .success(let handle):
            target = SimReverseConnectTarget(url: trimmed, state: .active(handle: handle))
            logger.info("Sim server dials \(trimmed, privacy: .public)")
        case .failure(let error):
            target = SimReverseConnectTarget(url: trimmed, state: .failed(Self.reverseConnectMessage(for: error)))
            logger.error("Sim server reverse connect to \(trimmed, privacy: .public) refused: \(error.localizedDescription, privacy: .public)")
        }
        reverseConnectTargets.append(target)
        return target
    }

    /// Stop dialing a client; a refused target just leaves the list.
    func removeReverseConnect(id: SimReverseConnectTarget.ID) async {
        guard let handle = reverseConnectTargets.first(where: { $0.id == id })?.handle else {
            reverseConnectTargets.removeAll { $0.id == id }
            return
        }
        await acquireBridge()
        defer { releaseBridge() }
        // A stop while waiting for the gate already removed every handle.
        guard reverseConnectTargets.contains(where: { $0.id == id }) else { return }
        let server = self.server
        await Task.detached(priority: .userInitiated) { server.removeReverseConnect(handle) }.value
        reverseConnectTargets.removeAll { $0.id == id }
    }

    private func clearReverseConnects() {
        if !reverseConnectTargets.isEmpty { reverseConnectTargets = [] }
        reverseConnectError = nil
    }

    /// nil when the server can dial `url`: an opc.tcp URL with host and port
    /// (the server needs the client's port explicitly).
    static func reverseConnectProblem(in url: String) -> String? {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let needsPort = String(localized: "Enter the client's URL with its port, e.g. \(defaultReverseConnectURL).")
        guard !trimmed.isEmpty else { return needsPort }
        if let problem = ConnectionURLValidator.problem(in: trimmed) { return problem }
        // opc.tcp is unknown to URLComponents; parse the authority as http.
        guard let schemeEnd = trimmed.range(of: "://"),
              URLComponents(string: "http://" + trimmed[schemeEnd.upperBound...])?.port != nil else {
            return needsPort
        }
        return nil
    }

    /// The bridge refuses hosts other than this Mac unless the server was
    /// started with network access; its own text for that is technical.
    static func reverseConnectMessage(for error: any Error) -> String {
        if OPCUAStatusCode(error: error)?.code == 0x80E6_0000 {   // BadSecurityModeInsufficient
            return String(localized: "The server dials other computers only when it was started with “Allow connections from the local network”.")
        }
        return error.localizedDescription
    }

    /// Validated port from the text field: digits only, 1024…65535.
    nonisolated static func validatedPort(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.allSatisfy(\.isNumber), let value = Int(trimmed),
              portRange.contains(value) else { return nil }
        return value
    }

    /// "Name:Type, Name:Type" → field definitions; nil when a type is unknown.
    nonisolated static func parseFieldList(_ text: String) -> [(name: String, builtinType: UInt8)]? {
        let types: [String: UInt8] = [
            "boolean": 1, "bool": 1, "sbyte": 2, "byte": 3, "int16": 4, "uint16": 5, "int32": 6,
            "uint32": 7, "int64": 8, "uint64": 9, "float": 10, "double": 11, "string": 12, "datetime": 13
        ]
        var fields: [(String, UInt8)] = []
        for item in text.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\n" }) {
            let parts = item.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[0].isEmpty, let type = types[parts[1].lowercased()] else { return nil }
            fields.append((parts[0], type))
        }
        return fields
    }

    // Diagnostics

    /// Poll the server log and live counters while a view shows them.
    func pollDiagnostics() async {
        while !Task.isCancelled {
            let server = self.server
            let known = lastLogGeneration
            let update = await Task.detached { () -> SimDiagnostics in
                let generation = server.serverLogGeneration
                return SimDiagnostics(generation: generation,
                                      lines: generation == known ? nil : server.serverLogLines,
                                      paused: Int(server.pausedSimulationCount),
                                      received: server.subscriberReceivedCount)
            }.value
            if let lines = update.lines {
                serverLog = lines
                lastLogGeneration = update.generation
            }
            pausedVariableCount = update.paused
            subscriberReceivedCount = update.received
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Bridge state read off the MainActor after a mutation.
    nonisolated private static func snapshot(of server: OPCUASimulationServer) -> SimServerState {
        SimServerState(
            isRunning: server.isRunning,
            endpointUrl: server.endpointUrl,
            appliedNodes: Int(server.customNodeCount),
            pendingNodes: Int(server.pendingNodeCount),
            failures: server.loadFailures.map {
                SimRawFailure(isReference: $0.isReference, nodeId: $0.nodeId.toString(),
                              referenceType: $0.referenceType?.toString(), target: $0.target?.toString(),
                              statusCode: $0.statusCode, message: $0.message)
            },
            publisherEnabled: server.isPublisherEnabled,
            subscriberEnabled: server.isSubscriberEnabled,
            endpoints: server.endpoints.map {
                SimServerEndpoint(securityPolicyUri: $0.securityPolicyUri, securityMode: $0.securityMode,
                                  userTokenTypes: $0.userTokenTypes.map(\.intValue))
            },
            remoteUrls: server.remoteEndpointUrls,
            namespaces: server.namespaceArray
        )
    }

    private func apply(_ state: SimServerState) {
        // Reverse connect handles belong to the running instance; an error
        // about the previous state ("start the server first") is stale.
        if !state.isRunning, !reverseConnectTargets.isEmpty { reverseConnectTargets = [] }
        if state.isRunning != isRunning { reverseConnectError = nil }
        isRunning = state.isRunning
        endpointURL = state.isRunning || state.appliedNodes > 0 ? state.endpointUrl : "opc.tcp://localhost:\(port)"
        // Exactly one of the two is non-zero: queued before the first build,
        // live afterwards.
        loadedNodeCount = state.appliedNodes + state.pendingNodes
        isPublishing = state.publisherEnabled
        isSubscribing = state.subscriberEnabled
        endpoints = state.endpoints
        remoteEndpointURLs = state.remoteUrls
        namespaceArray = state.namespaces
    }

    private func mergeFailures(plan: [SimServerLoadFailure], server raw: [SimRawFailure], snapshot: SimModelSnapshot?) {
        var names: [String: String] = [:]
        if let snapshot {
            for node in snapshot.nodes {
                if let id = SimModelPlanner.parseNodeId(node.nodeId) { names[id.toString()] = node.browseName }
            }
        } else {
            for failure in loadFailures { if let name = failure.browseName { names[failure.nodeId] = name } }
        }
        let planFailures = snapshot == nil ? loadFailures.filter { $0.id < 0 } : plan.map {
            var f = $0
            f.id = -1 - $0.id   // planner failures keep negative ids, server ones positive
            return f
        }
        let serverFailures = raw.enumerated().map { index, f in
            SimServerLoadFailure(id: index, isReference: f.isReference, nodeId: f.nodeId,
                                 browseName: names[f.nodeId], referenceType: f.referenceType,
                                 target: f.target, statusCode: f.statusCode, message: f.message)
        }
        loadFailures = planFailures + serverFailures
        failedNodeCount = loadFailures.count { !$0.isReference }
        failedReferenceCount = loadFailures.count { $0.isReference }
    }

    /// Log + toast for rejected elements, once per result. Details are in the
    /// status card's list.
    private func reportFailures() {
        let lines = loadFailures.map(\.line)
        guard !lines.isEmpty, lines != reportedFailures else { return }
        reportedFailures = lines
        for line in lines.prefix(200) {
            logger.error("Sim server rejected \(line, privacy: .public)")
        }
        ToastManager.postWarning(
            String(localized: "Some model elements could not be loaded"),
            message: String(localized: "\(failedNodeCount) nodes and \(failedReferenceCount) references were rejected. Open “Details” in the Simulation Server status to see why.")
        )
    }

    // Toggle application

    /// Record that a toggle changed and (re)start the off-main reconcile if idle.
    /// Overlapping flips collapse into the running reconcile via `togglesDirty`.
    private func scheduleToggleApply() {
        togglesDirty = true
        guard !isApplyingToggles else { return }
        Task { await applyToggles() }
    }

    /// Reconcile the bridge with the desired toggle state off the MainActor,
    /// looping until nothing is pending so the last flip always wins. Each pass
    /// holds the bridge gate, so it never overlaps load / start / stop.
    private func applyToggles() async {
        guard !isApplyingToggles else { return }
        isApplyingToggles = true
        defer { isApplyingToggles = false }

        while togglesDirty {
            await acquireBridge()
            togglesDirty = false

            // Snapshot the desired state (MainActor) before hopping off-main.
            let wantValues = simulateValues
            let wantEvents = simulateEvents
            let eventType = OPCUANodeId.parse(simEventType)
            let eventSource = OPCUANodeId.parse(simEventSource)
            let tick = UInt32(Self.clampedTick(simulationInterval))
            // PubSub needs a running server; while stopped the desired state is
            // kept and applied on the next start.
            let running = isRunning
            let wantPublish = publishViaPubSub && running
            let wantSub = subscribeViaPubSub && running
            let interval = Self.clampedInterval(pubInterval)
            let pubUrl = pubMulticastUrl
            let subUrl = subMulticastUrl
            let pubIds = publisherIds
            let subIds = subscribeExternal ? subscriberIds : publisherIds
            // An external DataSet needs its layout; an empty list would make the
            // bridge fall back to the loopback layout of the local variables.
            let fields = subscribeExternal
                ? Self.parseFieldList(subscriberFields).flatMap { $0.isEmpty ? nil : $0 } : []
            let hadPublish = isPublishing
            let hadSub = isSubscribing
            let server = self.server

            let outcome = await Task.detached(priority: .userInitiated) { () -> SimToggleOutcome in
                // Idempotent setters — always push the desired value.
                server.setSimulateValues(wantValues)
                server.setSimulateEvents(wantEvents)
                server.setEventSimulationType(eventType?.toObjC(), source: eventSource?.toObjC())
                server.setSimulationInterval(tick)

                var o = SimToggleOutcome()
                if wantPublish != hadPublish {
                    if wantPublish {
                        if let message = pubIds.validationError {
                            o.publishError = message
                        } else {
                            do { try server.enablePublisher(withInterval: interval, url: pubUrl, identifiers: pubIds.bridged()) }
                            catch { o.publishError = error.localizedDescription }
                        }
                    } else {
                        server.disablePublisher()
                    }
                }
                if wantSub != hadSub {
                    if wantSub {
                        if let message = subIds.validationError {
                            o.subscribeError = message
                        } else if let fields {
                            let defs = fields.map { field -> OPCServerPubSubField in
                                let f = OPCServerPubSubField()
                                f.name = field.name
                                f.builtinType = field.builtinType
                                return f
                            }
                            do { try server.enableSubscriber(withUrl: subUrl, identifiers: subIds.bridged(), fields: defs) }
                            catch { o.subscribeError = error.localizedDescription }
                        } else {
                            o.subscribeError = String(localized: "Describe the fields as “Name:Type”, separated by commas (types: Boolean, Int32, Float, Double, String …).")
                        }
                    } else {
                        server.disableSubscriber()
                    }
                }
                o.publishApplied = server.isPublisherEnabled
                o.subscribeApplied = server.isSubscriberEnabled
                return o
            }.value

            // Back on the MainActor: record the actual state, surface errors
            // and revert a toggle whose enable failed. The revert re-marks
            // dirty; the next pass sees want == applied and changes nothing.
            isPublishing = outcome.publishApplied
            isSubscribing = outcome.subscribeApplied
            releaseBridge()
            if let e = outcome.publishError {
                lastError = String(localized: "Publishing failed: \(e). The server log shows the cause.")
                if publishViaPubSub { publishViaPubSub = false }
            }
            if let e = outcome.subscribeError {
                lastError = String(localized: "Subscribing failed: \(e). The server log shows the cause.")
                if subscribeViaPubSub { subscribeViaPubSub = false }
            }
        }
    }

    // Mapping

    private static func clampedInterval(_ value: Double) -> Double {
        guard value.isFinite else { return 1000 }
        return min(max(value, pubIntervalRange.lowerBound), pubIntervalRange.upperBound)
    }

    private static func clampedTick(_ value: Double) -> Double {
        guard value.isFinite else { return 1000 }
        return min(max(value, tickRange.lowerBound), tickRange.upperBound)
    }

    nonisolated static let cancelledStatus = Int(0x802C_0000)

    nonisolated private static func descriptor(_ plan: SimNodePlan) -> OPCServerNodeDescriptor {
        let d = OPCServerNodeDescriptor()
        d.nodeId = plan.nodeId.toObjC()
        d.browseName = plan.browseName
        d.browseNameNamespace = plan.browseNamespace
        d.displayName = plan.displayName
        if !plan.description.isEmpty { d.nodeDescription = plan.description }
        d.nodeClass = mapNodeClass(plan.nodeClass)
        d.parentNodeId = plan.parent?.toObjC()
        d.referenceToParent = plan.referenceToParent?.toObjC()
        d.noParent = plan.noParent
        d.typeDefinition = plan.typeDefinition?.toObjC()
        d.dataType = plan.dataType?.toObjC()
        d.value = plan.value.map(variant)
        d.valueRank = plan.valueRank
        if !plan.arrayDimensions.isEmpty { d.arrayDimensions = plan.arrayDimensions.map { NSNumber(value: $0) } }
        d.accessLevel = plan.accessLevel
        d.writeMask = plan.writeMask
        d.isAbstract = plan.isAbstract
        d.symmetric = plan.symmetric
        if !plan.inverseName.isEmpty { d.inverseName = plan.inverseName }
        d.eventNotifier = plan.eventNotifier
        d.historizing = plan.historizing
        d.minimumSamplingInterval = plan.minimumSamplingInterval
        d.simulate = plan.simulate
        if plan.nodeClass == .method {
            d.inputArguments = plan.inputArguments.map(argument)
            d.outputArguments = plan.outputArguments.map(argument)
            d.inputArgumentsNodeId = plan.inputArgumentsNodeId?.toObjC()
            d.outputArgumentsNodeId = plan.outputArgumentsNodeId?.toObjC()
        }
        if !plan.enumValues.isEmpty {
            d.enumValues = plan.enumValues.map {
                let e = OPCServerEnumValue()
                e.value = $0.value
                e.name = $0.name
                if !$0.description.isEmpty { e.valueDescription = $0.description }
                return e
            }
            d.synthesizeEnumProperty = plan.synthesizeEnumProperty
        }
        if !plan.structureFields.isEmpty {
            d.structureFields = plan.structureFields.map {
                let f = OPCServerStructureField()
                f.name = $0.name
                f.dataType = $0.dataType?.toObjC()
                f.valueRank = $0.valueRank
                f.isOptional = $0.isOptional
                return f
            }
            d.binaryEncodingId = plan.binaryEncodingId?.toObjC()
        }
        return d
    }

    nonisolated private static func referenceDescriptor(_ plan: SimReferencePlan) -> OPCServerReferenceDescriptor {
        let r = OPCServerReferenceDescriptor()
        r.source = plan.source.toObjC()
        r.referenceType = plan.type.toObjC()
        r.target = plan.target.toObjC()
        r.isForward = plan.isForward
        return r
    }

    nonisolated private static func argument(_ arg: SimArgumentPlan) -> OPCServerMethodArgument {
        let a = OPCServerMethodArgument()
        a.name = arg.name
        a.valueRank = arg.valueRank
        if !arg.description.isEmpty { a.argDescription = arg.description }
        a.dataType = arg.dataType?.toObjC()
        return a
    }

    nonisolated private static func variant(_ value: SimValue) -> OPCVariant {
        switch value {
        case .bool(let b): return OPCVariant(bool: b)
        case .int(let v, let builtin):
            switch builtin {
            case 8: return OPCVariant(int64: v)
            case 6: return OPCVariant(int32: Int32(clamping: v))
            default:
                // SByte/Int16 (or an unknown id → Int32): clamped to the target
                // range, because the bridge rejects out-of-range numbers.
                let type = OPCBuiltinType(rawValue: builtin) ?? .int32
                let clamped: Int64 = switch type {
                case .sByte: Int64(Int8(clamping: v))
                case .int16: Int64(Int16(clamping: v))
                default: Int64(Int32(clamping: v))
                }
                let known = type == .sByte || type == .int16
                return OPCVariant(value: NSNumber(value: clamped), builtinType: known ? type : .int32, isArray: false)
            }
        case .uint(let v, let builtin):
            switch builtin {
            case 9: return OPCVariant(uInt64: v)
            case 7: return OPCVariant(uInt32: UInt32(clamping: v))
            default:
                let type = OPCBuiltinType(rawValue: builtin) ?? .uInt32
                let clamped: UInt64 = switch type {
                case .byte: UInt64(UInt8(clamping: v))
                case .uInt16: UInt64(UInt16(clamping: v))
                default: UInt64(UInt32(clamping: v))
                }
                let known = type == .byte || type == .uInt16
                return OPCVariant(value: NSNumber(value: clamped), builtinType: known ? type : .uInt32, isArray: false)
            }
        case .float(let f): return OPCVariant(float: f)
        case .double(let d): return OPCVariant(double: d)
        case .date(let date): return OPCVariant(date: date)
        case .bytes(let data): return OPCVariant(data: data)
        case .text(let text): return OPCVariant(string: text)
        case .array(let items): return OPCVariant(array: items as [NSString], type: .string)
        }
    }

    nonisolated private static func mapNodeClass(_ cls: SimNodeClass) -> OPCNodeClass {
        switch cls {
        case .object:        return .object
        case .variable:      return .variable
        case .method:        return .method
        case .objectType:    return .objectType
        case .variableType:  return .variableType
        case .referenceType: return .referenceType
        case .dataType:      return .dataType
        case .view:          return .view
        }
    }
}

// Helper types

/// Security settings captured on the MainActor for the off-main start.
nonisolated struct SimSecuritySettings: Sendable {
    var enableEncryption: Bool
    var allowNoneEndpoint: Bool
    var allowAnonymous: Bool
    var users: [String: String]
    var allowRemote: Bool
    var acceptAllClientCertificates: Bool

    /// Bridge configuration; with encryption the app's own client certificate
    /// is trusted so the built-in client can open a secure channel.
    func bridged() -> OPCServerSecurityConfiguration {
        let c = OPCServerSecurityConfiguration()
        c.enableEncryption = enableEncryption
        c.allowNoneEndpoint = allowNoneEndpoint
        c.allowAnonymous = allowAnonymous
        c.users = users
        c.allowRemote = allowRemote
        c.acceptAllClientCertificates = acceptAllClientCertificates
        c.certificateDirectory = CertificateTrustStore.pkiDir.appendingPathComponent("simserver", isDirectory: true).path
        if enableEncryption, CertificateTrustStore.ensureClientCertificate() {
            c.trustedCertificatePaths = [CertificateTrustStore.ownCertPath]
        }
        return c
    }
}

/// Cancellation flag shared with the detached load task.
nonisolated final class SimCancelFlag: Sendable {
    private let flag = Atomic<Bool>(false)
    var isSet: Bool { flag.load(ordering: .relaxed) }
    func set() { flag.store(true, ordering: .relaxed) }
    func reset() { flag.store(false, ordering: .relaxed) }
}

/// Throttles load progress from the bridge thread to ~10 updates per second.
nonisolated final class SimProgressSink: Sendable {
    private let lastReport = Mutex<ContinuousClock.Instant?>(nil)
    private let deliver: @Sendable (Int, Int) -> Void

    init(_ deliver: @escaping @Sendable (Int, Int) -> Void) {
        self.deliver = deliver
    }

    func report(_ done: Int, _ total: Int) {
        let now = ContinuousClock.now
        let due = lastReport.withLock { last -> Bool in
            if done < total, let last, now - last < .milliseconds(100) { return false }
            last = now
            return true
        }
        if due { deliver(done, total) }
    }
}

private nonisolated struct SimRawFailure: Sendable {
    let isReference: Bool
    let nodeId: String
    let referenceType: String?
    let target: String?
    let statusCode: UInt32
    let message: String
}

// Bridge state after a mutation, read off the MainActor.
private nonisolated struct SimServerState: Sendable {
    let isRunning: Bool
    let endpointUrl: String
    let appliedNodes: Int
    let pendingNodes: Int
    let failures: [SimRawFailure]
    let publisherEnabled: Bool
    let subscriberEnabled: Bool
    let endpoints: [SimServerEndpoint]
    let remoteUrls: [String]
    let namespaces: [String]
}

private nonisolated struct SimLoadOutcome: Sendable {
    let plan: SimLoadPlan
    let cancelled: Bool
    let keptPrevious: Bool
    let error: String?
    let restartFailure: SimStartFailure?
    var eventTypes: [SimNodeChoice] = []
    var eventSources: [SimNodeChoice] = []
    /// The load stopped the running server to restart it with the model's namespace.
    var stoppedServer = false
    let fingerprint: UInt64
    let state: SimServerState
}

private nonisolated struct SimDiagnostics: Sendable {
    let generation: UInt64
    let lines: [String]?
    let paused: Int
    let received: UInt64
}

// Result of one off-main toggle reconcile pass: the actual PubSub state plus
// any enable errors to surface on the MainActor.
private nonisolated struct SimToggleOutcome: Sendable {
    var publishError: String? = nil
    var subscribeError: String? = nil
    var publishApplied = false
    var subscribeApplied = false
}
