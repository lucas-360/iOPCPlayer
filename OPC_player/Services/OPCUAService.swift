//
//  OPCUAService.swift
//  OPC_player
//
//  Service layer for OPC UA operations - wraps the Objective-C bridge
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Combine

/// One monitored item to create (see `createMonitoredItems`).
nonisolated struct MonitoredItemRequest: Sendable, Equatable {
    var nodeId: OPCUANodeId
    var displayName: String
    var samplingInterval: Double = OPCUAService.settingsSamplingInterval
    var queueSize: UInt32 = OPCUAService.settingsQueueSize
    var discardOldest = true
    var filter: OPCUADataChangeFilter = .default
    var mode: OPCMonitoringMode = .reporting
}

/// Event monitor settings (OfType, select and where clauses).
nonisolated struct EventMonitorRequest: Sendable, Equatable {
    var nodeId: OPCUANodeId = .server
    var ofType: OPCUANodeId?
    var selectFields: [String]?
    var whereField: String?
    var whereOp: Int32 = -1
    var whereValue: String?
    var samplingInterval: Double = 0
    /// Events arrive in bursts (alarm floods, ConditionRefresh re-sends every
    /// retained condition at once): a queue of 1 would keep only the newest
    /// event per publish cycle. Servers revise this down to their maximum.
    var queueSize: UInt32 = 10_000
}

/// An event monitor of the plan and where it lives on the current session.
nonisolated struct EventMonitorStatus: Sendable, Equatable {
    let localId: UUID
    /// nil while it waits to be re-created.
    let key: OPCUAMonitoredItem.Key?
    let revisedQueueSize: UInt32?
    let lastError: String?
}

/// The server announced that it shuts down (ServerStatus, Part 5 §12.6).
nonisolated struct ServerShutdownNotice: Equatable, Sendable {
    /// SecondsTillShutdown when the notice arrived (0: State is Shutdown, no countdown).
    let secondsTillShutdown: UInt32
    /// ShutdownReason text (may be empty).
    let reason: String
    let announcedAt: Date

    var shutdownAt: Date { announcedAt.addingTimeInterval(TimeInterval(secondsTillShutdown)) }
}

/// Values of nodes the UI watches outside the user's subscriptions
/// (`OPCUAService.watchValues`): no row in `subscriptions`, the plan, the Data
/// Monitor or the recording, re-created after every reconnect.
nonisolated final class ValueWatch: Sendable {
    typealias Batch = [OPCUANodeId: [OPCUADataValue]]

    let id: UUID
    /// Nodes the server refused when the watch started, with their status.
    let failedNodes: [OPCUANodeId: OPCUAStatusCode]
    private let stream: AsyncStream<Batch>
    private let stop: @Sendable () -> Void

    init(id: UUID, values: AsyncStream<Batch>, failedNodes: [OPCUANodeId: OPCUAStatusCode],
         stop: @escaping @Sendable () -> Void) {
        self.id = id
        self.stream = values
        self.failedNodes = failedNodes
        self.stop = stop
    }

    /// Every value the server queued per node, oldest first, one element per
    /// publish (single consumer). Finishes on `cancel()`, when the consuming
    /// task is cancelled, on disconnect and on any connect other than
    /// `reconnectPreservingSubscriptions`. The sequence and its iterator
    /// keep the watch alive.
    var values: Values { Values(stream: stream, owner: self) }

    /// Deletes the items on the server and finishes `values` (idempotent).
    func cancel() { stop() }

    // Released by everyone (the caller, `values`, an iterator): the watch ends.
    deinit { stop() }

    nonisolated struct Values: AsyncSequence, Sendable {
        typealias Element = Batch
        fileprivate let stream: AsyncStream<Batch>
        fileprivate let owner: ValueWatch

        func makeAsyncIterator() -> Iterator {
            Iterator(base: stream.makeAsyncIterator(), owner: owner)
        }

        nonisolated struct Iterator: AsyncIteratorProtocol {
            fileprivate var base: AsyncStream<Batch>.Iterator
            fileprivate let owner: ValueWatch

            mutating func next() async -> Batch? {
                await base.next(isolation: nil)
            }

            mutating func next(isolation actor: isolated (any Actor)?) async -> Batch? {
                await base.next(isolation: actor)
            }
        }
    }
}

/// A standard aggregate function for `OPCUAService.readHistoryProcessed`
/// (Part 13; the server's AggregateFunctions folder lists what it supports).
nonisolated struct HistoryAggregate: Hashable, Sendable, Identifiable {
    let nodeId: OPCUANodeId
    var id: OPCUANodeId { nodeId }

    init(_ nodeId: OPCUANodeId) { self.nodeId = nodeId }

    static let interpolative = HistoryAggregate(OPCUANodeId(numericId: 2341))
    static let average = HistoryAggregate(OPCUANodeId(numericId: 2342))
    static let timeAverage = HistoryAggregate(OPCUANodeId(numericId: 2343))
    static let total = HistoryAggregate(OPCUANodeId(numericId: 2344))
    static let minimum = HistoryAggregate(OPCUANodeId(numericId: 2346))
    static let maximum = HistoryAggregate(OPCUANodeId(numericId: 2347))
    static let range = HistoryAggregate(OPCUANodeId(numericId: 2350))
    static let count = HistoryAggregate(OPCUANodeId(numericId: 2352))
    static let start = HistoryAggregate(OPCUANodeId(numericId: 2357))
    static let end = HistoryAggregate(OPCUANodeId(numericId: 2358))
    static let delta = HistoryAggregate(OPCUANodeId(numericId: 2359))

    /// The aggregates a history view usually offers, in menu order.
    static let common: [HistoryAggregate] = [
        .average, .minimum, .maximum, .interpolative, .timeAverage, .total, .range, .count, .start, .end, .delta,
    ]

    /// English name (localized); the NodeId text for other aggregates.
    var name: String {
        switch nodeId {
        case Self.interpolative.nodeId: String(localized: "Interpolative")
        case Self.average.nodeId: String(localized: "Average")
        case Self.timeAverage.nodeId: String(localized: "Time Average")
        case Self.total.nodeId: String(localized: "Total")
        case Self.minimum.nodeId: String(localized: "Minimum")
        case Self.maximum.nodeId: String(localized: "Maximum")
        case Self.range.nodeId: String(localized: "Range")
        case Self.count.nodeId: String(localized: "Count")
        case Self.start.nodeId: String(localized: "Start")
        case Self.end.nodeId: String(localized: "End")
        case Self.delta.nodeId: String(localized: "Delta")
        default: nodeId.toString()
        }
    }
}

/// Result of a Call that the server did not reject: the method's own status
/// (Good, GoodX or Uncertain), its outputs and the per-input results.
struct MethodCallOutcome {
    let status: OPCUAStatusCode
    let outputs: [OPCUAVariant]
    /// One per input argument when the server reported them (may be empty).
    let inputArgumentResults: [OPCUAStatusCode]
}

/// A server found by FindServers at a discovery URL.
nonisolated struct DiscoveredServer: Identifiable, Sendable, Equatable {
    enum Kind: UInt32, Sendable {
        case server = 0, client = 1, clientAndServer = 2, discoveryServer = 3
    }
    var id: String { applicationUri.isEmpty ? (discoveryUrls.first ?? name) : applicationUri }
    let name: String
    let applicationUri: String
    let productUri: String
    let kind: Kind
    let discoveryUrls: [String]
}

/// A server an LDS-ME knows from multicast discovery (FindServersOnNetwork).
nonisolated struct NetworkServerRecord: Identifiable, Sendable, Equatable {
    var id: UInt32 { recordId }
    let recordId: UInt32
    let serverName: String
    let discoveryUrl: String
    let capabilities: [String]
}

@MainActor
final class OPCUAService: ObservableObject {
    // Published Properties

    @Published private(set) var connectionState: OPCUAConnectionState = .disconnected
    @Published private(set) var serverInfo: OPCUAServerInfo?
    @Published private(set) var namespaceArray: [String] = []
    @Published private(set) var serverCapabilities = ServerCapabilities()
    /// Live subscriptions and items of the current session.
    @Published private(set) var subscriptions: [OPCUASubscription] = []
    @Published private(set) var recentDataChanges: [OPCUADataChange] = []
    /// Only the newest batch of data changes from the most recent publish,
    /// in chronological (oldest→newest) order. Consumers building per-item
    /// time series (sparklines, charts) must drive off THIS, not the rolling
    /// `recentDataChanges` log — that log republishes its whole contents on
    /// every change, which would re-append every historical sample repeatedly.
    @Published private(set) var latestDataChanges: [OPCUADataChange] = []
    @Published private(set) var recentEvents: [OPCUAEvent] = []
    /// Only the events of the most recent publish, oldest first (like
    /// `latestDataChanges`): consumers keeping their own log append each batch
    /// once, also when one batch is larger than the `recentEvents` cap.
    @Published private(set) var latestEvents: [OPCUAEvent] = []
    @Published private(set) var lastError: String?

    /// Auto-reconnect state from the client's session events. `reconnectAttempts`
    /// is the number of the attempt now running (1 after a drop).
    @Published private(set) var isReconnecting: Bool = false
    @Published private(set) var reconnectAttempts: Int = 0
    @Published private(set) var lastConnectivityMessage: String?
    /// Why the last reconnect attempt failed (status explanation).
    @Published private(set) var lastReconnectError: String?
    /// When the client tries next; nil while an attempt runs or none is planned.
    @Published private(set) var nextReconnectAt: Date?
    /// Start of the current outage.
    @Published private(set) var disconnectedSince: Date?
    /// Warning/error lines open62541 logged during the last failed connect
    /// (e.g. why the server rejected the certificate); nil after a success.
    @Published private(set) var lastConnectDiagnostics: String?
    /// OPC UA status of the last failed connect (connect, connectReverse or a
    /// manual reconnect), published before the error is thrown; nil after a
    /// success and when the failure carried no status.
    @Published private(set) var lastConnectStatus: OPCUAStatusCode?
    /// The automatic reconnect gave up on a permanent error (credentials,
    /// certificate …): the client is kept but waits for `retryReconnectNow()`.
    /// False again once a session is back, on a retry and on disconnect.
    @Published private(set) var isReconnectStopped = false
    /// Bumped after a new session once subscriptions, monitored items and
    /// event monitors are re-created on it.
    @Published private(set) var sessionGeneration = 0
    /// True while a restore re-creates subscriptions; consumers keep their
    /// per-item state through the swap.
    @Published private(set) var isRestoringSubscriptions = false
    /// Old -> new server ids, published before `subscriptions` changes after
    /// a restore. View state keyed by `OPCUAMonitoredItem.Key` (selection,
    /// dashboard focus, Data Monitor pause snapshot, update order) maps its
    /// keys with `remap.map(_:)`. NavigationState is remapped by
    /// ConnectionPool. MonitorSessionStore does not follow it yet: its pause
    /// snapshot and update order must subscribe to this publisher and re-key
    /// with `remap.map(_:)` (Data Monitor work, not done here).
    @Published private(set) var monitoredItemRemap: MonitoredItemRemap?
    /// Parts of the plan that are not live yet (waiting, failed, given up).
    @Published private(set) var pendingRestore: [PendingRestoreItem] = []
    /// Bumped on every change of the plan (subscriptions, items, event monitors).
    @Published private(set) var planRevision = 0
    /// Bumped when a connect has finished: namespaces and capabilities are
    /// loaded and a manual reconnect's plan is restored (`.connected` comes
    /// earlier). Workspace restore waits for it.
    @Published private(set) var completedConnects = 0
    /// Bumped when a new session brought a reordered namespace table: node
    /// ids held elsewhere (browse tree, favorites) may point elsewhere now.
    @Published private(set) var namespaceTableGeneration = 0
    /// Target of "Add to Data Monitor" and drops; nil = the first subscription.
    /// A choice follows its subscription through reconnects and is remembered
    /// per endpoint URL by the subscription's position and publishing
    /// interval, so it is selected again when the user re-creates the same
    /// subscriptions after a relaunch or a fresh connect.
    @Published var defaultSubscriptionId: UInt32? {
        didSet {
            guard !adjustingDefaultSubscription, defaultSubscriptionId != oldValue else { return }
            rememberDefaultSubscription()
        }
    }

    /// Read-only connection (live plant): Write, Call, AddNodes/DeleteNodes/
    /// AddReferences and HistoryUpdate fail with `OPCUAError.readOnly` before
    /// anything is sent. Read-like server methods (ConditionRefresh,
    /// GetMonitoredItems) stay allowed. Settable before and after connect; it
    /// belongs to this connection and survives reconnects and disconnects.
    @Published var isReadOnly = false

    /// ServerStatus.State of the connected server (Part 5 §12.6: 0 Running,
    /// 1 Failed, 2 NoConfiguration, 3 Suspended, 4 Shutdown, 5 Test,
    /// 6 CommunicationFault, 7 Unknown), from the service's own hidden
    /// monitored item; nil before the first value and without a session.
    @Published private(set) var serverState: Int32?
    /// Set while the server announces that it shuts down (State Shutdown or
    /// SecondsTillShutdown > 0); nil again when it runs normally, on a new
    /// session and on disconnect.
    @Published private(set) var serverShutdown: ServerShutdownNotice?
    /// Bumped when the server's address space changed: a GeneralModelChange
    /// or SemanticChange event, a new namespace table, or nodes this
    /// connection added or deleted. At most once per second during bursts.
    @Published private(set) var addressSpaceGeneration = 0

    /// Watch ServerStatus and model change events in a hidden subscription
    /// (`serverState`, `serverShutdown`, `addressSpaceGeneration`). Read on
    /// the next connect.
    var monitorsServerStatus = true

    /// Persist data changes, events/alarms, connections and method calls to the
    /// local SQLite history (visible in the History view). Starts from the
    /// remembered choice; toggling it remembers the new one.
    @Published var persistToDatabase: Bool = AppSettings.recordHistoryByDefault {
        didSet {
            guard persistToDatabase != oldValue else { return }
            if remembersRecordingChoice {
                AppSettings.withDefaults(defaults) { AppSettings.recordHistoryByDefault = persistToDatabase }
            }
            enqueueRecording { service in await service.applyRecordingState(announce: true) }
        }
    }

    /// When on, only nodes marked via `setLogging` are written to the history.
    @Published var logOnlyMarkedNodes: Bool = AppSettings.defaults.bool(forKey: "logOnlyMarkedNodes") {
        didSet { defaults.set(logOnlyMarkedNodes, forKey: "logOnlyMarkedNodes") }
    }

    /// Nodes marked for change logging on the current server (kept per URL).
    @Published private(set) var loggedNodeIds: Set<String> = []

    /// Recording session of this connection (several connections record in parallel).
    private(set) var recordingSessionId: Int64?
    /// connection_history row of this connection (exists while recording or
    /// once recording ran); closed with the reason the connection ended.
    private var connectionRecordId: Int64?
    /// The automatic reconnect gave up: the recording ended as "lost" and
    /// starts again when a session is back.
    private var recordingPausedByOutage = false

    /// Custom data types of this server; namespace indices are per server, so
    /// every connection resolves its own.
    private(set) lazy var typeRegistry = CustomTypeRegistry()

    // Private Properties

    // OPCUAClient and BridgeExecutor are Sendable, so deinit may read them.
    private var client: OPCUAClient?
    /// Serial queue of this connection for every blocking bridge call.
    private var executor: BridgeExecutor?
    private var currentEndpointUrl: String?
    private var currentConfiguration: OPCUAClientConfiguration?
    /// Set while a user-initiated disconnect tears the session down, so the
    /// session callback ignores the resulting "session closed" and does
    /// not flip the UI into a false "Reconnecting…" state. Reset on connect.
    private var userInitiatedDisconnect = false
    /// Recording toggles write the default for new connections (off in tests).
    private let remembersRecordingChoice: Bool
    /// Recording, write, method-call and connection history.
    let database: DatabaseManager
    /// Recording choice, change-logging marks and remembered default
    /// subscriptions (`.standard` in the app, an isolated suite in tests).
    private let settingsStore: AppSettings.Store
    private var defaults: UserDefaults { settingsStore.defaults }
    /// Client whose handshake runs (for cancelReverseConnect).
    private var connectingClient: OPCUAClient?
    /// Set for a reverse connection: a manual reconnect listens again.
    private(set) var reverseParameters: ReverseConnectParameters?

    /// What the user set up; the live `subscriptions` are derived from it.
    /// Readable for the workspace snapshot (OPCUAService+Workspace).
    private(set) var plan: [SubscriptionSpec] = []
    /// Kept across a manual reconnect (`reconnectPreservingSubscriptions`),
    /// also when it failed: the next connect to the same URL restores it.
    /// Only `disconnect()` or a connect to another server drops it.
    private var preservedPlan: PreservedPlan?
    /// Reverse parameters kept across a failed manual reconnect; dropped by
    /// `disconnect()` and by any public connect.
    private var preservedReverse: ReverseConnectParameters?

    private struct PreservedPlan {
        let url: String
        let plan: [SubscriptionSpec]
        let namespaces: [String]
        /// Plan id of `defaultSubscriptionId`, which changes with the session.
        let defaultSubscription: UUID?
    }

    /// Set while the service itself moves `defaultSubscriptionId` (restore,
    /// delete, disconnect), so only a choice of the user is remembered.
    private var adjustingDefaultSubscription = false

    // Service-owned monitoring (not in the plan, `subscriptions` or recording)

    private struct WatchSpec {
        let nodes: [OPCUANodeId]
        let samplingInterval: Double
        let queueSize: UInt32
        /// Internal watches (server status) are dropped with the session,
        /// not finished for a manual reconnect.
        let isInternal: Bool
        let deliver: @MainActor ([OPCUANodeId: [OPCUADataValue]]) -> Void
        let finish: @MainActor () -> Void
        /// clientHandle -> node of the items on the current session.
        var handles: [UInt32: OPCUANodeId] = [:]
        var itemIds: [UInt32] = []
    }
    private var watches: [UUID: WatchSpec] = [:]
    /// clientHandle -> watch, for routing notifications.
    private var watchHandles: [UInt32: UUID] = [:]
    private var creatingWatches: Set<UUID> = []
    /// Handles of the model change event monitors.
    private var modelChangeHandles: Set<UInt32> = []
    private var hiddenSubscriptionId: UInt32?
    private var hiddenSubscriptionCreation: Task<UInt32, any Error>?
    /// Bumped when the hidden subscription belongs to the past (new session,
    /// lost, closed): work of an older generation is discarded.
    private var hiddenGeneration = 0
    private var hiddenRestoreTask: Task<Void, Never>?
    private var serverStatusWatchId: UUID?
    private var addressSpaceChangeTask: Task<Void, Never>?
    private var addressSpaceChangePending = false
    private var statusSecondsTillShutdown: UInt32 = 0
    private var statusShutdownReason = ""
    private var loggedNodesSaveTask: Task<Void, Never>?
    /// Reads ServerStatus while no hidden subscription can watch it.
    private var statusPollTask: Task<Void, Never>?
    private static let hiddenPublishingInterval: Double = 250
    private static let statusPollInterval: Duration = .seconds(5)
    /// State 2259, SecondsTillShutdown 2992, ShutdownReason 2993.
    private static let serverStatusNodes = [OPCUANodeId(numericId: 2259), OPCUANodeId(numericId: 2992),
                                            OPCUANodeId(numericId: 2993)]
    private static let badTooManySubscriptions: UInt32 = 0x8077_0000

    /// clientHandle -> display name, for data change notifications.
    private var monitoredItemNodeNames: [UInt32: String] = [:]
    private var clientHandleToKey: [UInt32: OPCUAMonitoredItem.Key] = [:]
    /// Items a restore re-created whose new ids are not shown yet, with the
    /// newest value each delivered meanwhile. Until the commit the rows still
    /// carry the previous ids, and another item may now be live under one of
    /// them, so these values wait here and land in their own row at the commit.
    private var uncommittedValues: [UInt32: UncommittedValue] = [:]
    private struct UncommittedValue {
        var value: OPCUADataValue?
        var time: Date?
    }
    /// Position of each live item in `subscriptions`; nil after a structural change.
    private var positionIndex: [OPCUAMonitoredItem.Key: (subscription: Int, item: Int)]?
    private var nextClientHandle: UInt32 = 1

    private var restoreTask: Task<Void, Never>?
    private var restoreGeneration = 0
    /// Namespace table of the previous session while the new one still has
    /// to be compared (NamespaceArray, server info, capabilities re-read).
    private var sessionRefreshNamespaces: [String]?
    /// A new session's restore has not completed (`sessionGeneration` due).
    private var sessionGenerationDue = false
    /// A pass for pending work was asked for while one ran.
    private var restoreRequested = false
    private var retryTask: Task<Void, Never>?
    private var retryBackoffIndex = 0
    private var remapSequence = 0
    private var subscriptionCreation: Task<UInt32, any Error>?

    private var recordingTask: Task<Void, Never>?
    private var persistBuffer: [OPCUADataChange] = []
    private var persistBufferSession: Int64?
    private var persistFlushTask: Task<Void, Never>?

    /// Automatic retries per item before it waits for the next session.
    private static let maxAutomaticAttempts = 5
    private static let retryDelays: [Duration] = [.seconds(5), .seconds(15), .seconds(30), .seconds(60)]

    /// Cap for the rolling data-change and event logs, from Settings
    /// ("Max recent changes"). Read per batch so a change applies immediately.
    private var maxRecentItems: Int {
        min(max(AppSettings.withDefaults(defaults) { AppSettings.maxRecentChanges }, 1), 10_000)
    }

    // Initialization

    /// `remembersRecordingChoice: false`: toggling recording does not change
    /// the default for new connections (tests).
    /// `database`: where recordings, writes and connections are stored
    /// (tests pass a temporary file; the app uses `.shared`).
    nonisolated init(remembersRecordingChoice: Bool = true, database: DatabaseManager = .shared) {
        self.remembersRecordingChoice = remembersRecordingChoice
        self.database = database
        settingsStore = AppSettings.store
    }

    /// The same with its own `defaults` for the recording choice and the
    /// per-server marks (tests: an isolated suite). On the main actor, so the
    /// published flags can start from that store.
    init(remembersRecordingChoice: Bool = true, database: DatabaseManager = .shared, defaults: UserDefaults) {
        self.remembersRecordingChoice = remembersRecordingChoice
        self.database = database
        settingsStore = AppSettings.Store(defaults: defaults)
        _persistToDatabase = Published(initialValue: AppSettings.withDefaults(defaults) {
            AppSettings.recordHistoryByDefault
        })
        _logOnlyMarkedNodes = Published(initialValue: defaults.bool(forKey: "logOnlyMarkedNodes"))
    }

    deinit {
        // The teardown blocks (worker join, CloseSession): never on the main thread.
        executor?.invalidate()
        if let client {
            Task.detached(priority: .utility) { client.disconnect() }
        }
    }

    // Connection Management

    /// Validates an OPC UA endpoint URL
    /// - Parameter url: The URL string to validate
    /// - Throws: OPCUAError.connectionFailed if the URL is invalid
    static func validateEndpointUrl(_ url: String) throws {
        guard !url.isEmpty else {
            throw OPCUAError.connectionFailed(String(localized: "Server URL cannot be empty"))
        }

        // Check for valid URL scheme (opc.tcp:// or opc.https://)
        let validSchemes = ["opc.tcp://", "opc.https://"]
        let hasValidScheme = validSchemes.contains { url.lowercased().hasPrefix($0) }

        guard hasValidScheme else {
            throw OPCUAError.connectionFailed(String(localized: "Invalid URL scheme. Use 'opc.tcp://' or 'opc.https://'"))
        }

        let urlWithoutScheme = url
            .replacingOccurrences(of: "opc.tcp://", with: "http://")
            .replacingOccurrences(of: "opc.https://", with: "https://")

        guard let urlComponents = URLComponents(string: urlWithoutScheme) else {
            throw OPCUAError.connectionFailed(String(localized: "Malformed URL format"))
        }

        guard let host = urlComponents.host, !host.isEmpty else {
            throw OPCUAError.connectionFailed(String(localized: "URL must contain a valid hostname"))
        }

        // Validate port range (if specified)
        if let port = urlComponents.port {
            guard port > 0 && port <= 65535 else {
                throw OPCUAError.connectionFailed(String(localized: "Port number must be between 1 and 65535"))
            }
        }

        // Check for potentially dangerous characters (basic sanitization)
        let dangerousChars = CharacterSet(charactersIn: "\"'<>|&;")
        if url.rangeOfCharacter(from: dangerousChars) != nil {
            throw OPCUAError.connectionFailed(String(localized: "URL contains invalid characters"))
        }
    }

    func connect(to endpointUrl: String, configuration: OPCUAClientConfiguration = OPCUAClientConfiguration()) async throws {
        // A new connect replaces what a failed manual reconnect kept: a later
        // Reconnect must dial this server, not listen on the old port.
        preservedReverse = nil
        try await openForward(to: endpointUrl, configuration: configuration)
    }

    private func openForward(to endpointUrl: String, configuration: OPCUAClientConfiguration) async throws {
        try Self.validateEndpointUrl(endpointUrl)
        try await openConnection(configuration: configuration, reverse: nil) { client in
            try client.connect(toEndpoint: endpointUrl)
            return endpointUrl
        }
    }

    /// Where a reverse connection listens (Part 6 §7.1.3).
    struct ReverseConnectParameters: Sendable, Equatable {
        var port: UInt16
        /// Empty: all interfaces.
        var listenHosts: [String] = []
        var timeout: Duration = .seconds(60)
        /// ApplicationUri of the server that may connect, recommended always.
        /// Over SecurityMode None it is only what the peer claims, so a user
        /// name login over None is refused either way
        /// (BadSecurityModeInsufficient).
        var expectedServerUri: String?
    }

    /// Reverse connect: listen until the server connects to us (through a
    /// firewall that blocks outgoing connections). A server other than
    /// `expectedServerUri` is rejected before any session or credential is
    /// sent (BadServerUriInvalid); with Sign or SignAndEncrypt the check rests
    /// on the server's certificate, over None on its own claim, which is why
    /// a user name login over None is refused. Auto-reconnect listens again; a manual
    /// reconnect (`reconnectPreservingSubscriptions`) does too.
    func connectReverse(_ parameters: ReverseConnectParameters,
                        configuration: OPCUAClientConfiguration = OPCUAClientConfiguration()) async throws {
        preservedReverse = nil
        try await openReverse(parameters, configuration: configuration)
    }

    private func openReverse(_ parameters: ReverseConnectParameters,
                             configuration: OPCUAClientConfiguration) async throws {
        guard parameters.port > 0 else {
            throw OPCUAError.connectionFailed(String(localized: "Port number must be between 1 and 65535"))
        }
        let timeoutMs = UInt32(clamping: parameters.timeout.components.seconds * 1000
                                         + parameters.timeout.components.attoseconds / 1_000_000_000_000_000)
        let uri = parameters.expectedServerUri.flatMap { $0.isEmpty ? nil : $0 }
        try await openConnection(configuration: configuration, reverse: parameters) { client in
            try client.connectReverse(onPort: parameters.port, listenHosts: parameters.listenHosts,
                                      timeout: timeoutMs, expectedServerUri: uri)
            return client.endpointUrl ?? "opc.tcp://reverse:\(parameters.port)"
        }
    }

    /// Stops a reverse connect that is still waiting for the server.
    func cancelReverseConnect() {
        connectingClient?.cancelReverseConnect()
    }

    /// Shared by connect and connectReverse: the blocking `handshake` runs on
    /// the new connection's queue and returns the server's endpoint URL.
    private func openConnection(configuration: OPCUAClientConfiguration,
                                reverse: ReverseConnectParameters?,
                                handshake: @escaping @Sendable (OPCUAClient) throws -> String) async throws {
        // Clean up any existing connection before creating a new one (a
        // plan kept for a manual reconnect survives this).
        if client != nil {
            await closeConnection()
        }

        // A fresh connect is user-initiated: re-arm the callback reconnect path
        // that a preceding disconnect() may have suppressed.
        userInitiatedDisconnect = false
        connectionState = .connecting
        lastError = nil

        let config = configuration.toObjC()
        let newClient = OPCUAClient(config: config)
        let newExecutor = BridgeExecutor(label: "com.opcplayer.bridge.\(UUID().uuidString.prefix(8))")

        setupCallbacks(for: newClient)
        connectingClient = newClient
        defer { if connectingClient === newClient { connectingClient = nil } }

        do {
            // The blocking handshake runs on the connection's own queue, so
            // the UI stays responsive until the server answers or it times out.
            // Cancelling ends a reverse connect's wait at once.
            let endpointUrl = try await withTaskCancellationHandler {
                try await newExecutor.run { try handshake(newClient) }
            } onCancel: {
                newClient.cancelReverseConnect()
            }

            // Cooperative cancellation: a disconnect() or a second connect() may
            // have cancelled us while the handshake was in flight. Discard the
            // half-open session rather than surfacing it as connected.
            try Task.checkCancellation()

            client = newClient
            executor = newExecutor
            lastConnectDiagnostics = nil
            lastConnectStatus = nil
            currentEndpointUrl = endpointUrl
            reverseParameters = reverse
            currentConfiguration = configuration
            connectionState = .connected
            typeRegistry.attach(self)

            // Log the successful connection (username is hashed, never stored plaintext).
            loadLoggedNodes(for: endpointUrl)
            recordingPausedByOutage = false
            await enqueueRecording { service in
                // Also writes the connection record (applyRecordingState).
                await service.applyRecordingState(announce: false)
            }.value

            newClient.startAsyncProcessing()

            // Load server info (non-fatal if fails)
            await loadServerInfo()
            if let namespaces = await loadNamespaceArray() { resolveLoggedNodes(in: namespaces) }
            await loadServerCapabilities()

            // A manual reconnect re-creates what the user had on the same server.
            if let preserved = preservedPlan {
                preservedPlan = nil
                // Watches of another server end; the same server gets them back.
                if preserved.url != endpointUrl { finishWatches() }
                if preserved.url == endpointUrl, !preserved.plan.isEmpty {
                    plan = preserved.plan
                    for index in plan.indices {
                        plan[index].forgetSession()
                        plan[index].lostReason = nil
                    }
                    planChanged()
                    startRestore(newSession: true, oldNamespaces: preserved.namespaces)
                    await restoreTask?.value
                    if let localId = preserved.defaultSubscription, defaultSubscriptionId == nil {
                        adjustDefaultSubscription(plan.first { $0.localId == localId }?.liveId)
                    }
                } else {
                    isRestoringSubscriptions = false
                }
            }
            restoreRememberedDefaultSubscription()
            // Server status, model changes and the UI's watches, off the
            // connect path (`hiddenMonitoringReady()` waits for it).
            restoreHiddenMonitoring()
            completedConnects &+= 1
        } catch {
            // Read before the teardown: the client's log goes with it.
            let diagnostics = newClient.lastConnectDiagnostics.trimmingCharacters(in: .whitespacesAndNewlines)
            lastConnectDiagnostics = diagnostics.isEmpty ? nil : diagnostics
            lastConnectStatus = OPCUAStatusCode(error: error)
            // Detach callbacks so a late state notification can't resurrect the
            // discarded session, then tear it down off the MainActor. lastError
            // is deliberately NOT set: the caller's toast is the only channel.
            Self.detachCallbacks(from: newClient)
            newExecutor.invalidate()
            await BridgeExecutor.teardown {
                newClient.stopAsyncProcessing()
                newClient.disconnect()
            }
            if preservedPlan == nil, restoreTask == nil { isRestoringSubscriptions = false }

            // A cancelled attempt (disconnect / newer connect) is not a failure,
            // even when the blocking handshake itself errored (e.g. timed out)
            // before the cancellation check was reached.
            if error is CancellationError || Task.isCancelled {
                connectionState = .disconnected
                throw CancellationError()
            }

            let errorMessage = Self.connectFailureMessage(OPCUAError.describe(error), diagnostics: diagnostics)
            connectionState = .error(errorMessage)
            throw OPCUAError.connectionFailed(errorMessage)
        }
    }

    /// Disconnects and connects again to the same server, then re-creates
    /// every subscription, monitored item and event monitor. Consumers keep
    /// their per-item state through the gap (`isRestoringSubscriptions`) and
    /// follow the new ids (`monitoredItemRemap`). `configuration` replaces the
    /// current one (changed login, security or timeouts); nil keeps it. A
    /// reverse connection listens again with its parameters.
    func reconnectPreservingSubscriptions(configuration newConfiguration: OPCUAClientConfiguration? = nil) async throws {
        // After a failed attempt the plan still waits in `preservedPlan`.
        guard let url = currentEndpointUrl ?? preservedPlan?.url,
              let configuration = newConfiguration ?? currentConfiguration else {
            throw OPCUAError.notConnected
        }
        if currentEndpointUrl != nil {
            preservedPlan = PreservedPlan(
                url: url, plan: plan, namespaces: namespaceArray,
                defaultSubscription: defaultSubscriptionId.flatMap { id in plan.first { $0.liveId == id }?.localId })
        }
        isRestoringSubscriptions = true
        do {
            // The internal entry points keep `preservedReverse`, which the
            // public connects drop.
            if let reverse = reverseParameters ?? preservedReverse {
                preservedReverse = reverse
                try await openReverse(reverse, configuration: configuration)
            } else {
                try await openForward(to: url, configuration: configuration)
            }
            preservedReverse = nil
        } catch {
            // The plan stays in `preservedPlan`: the next connect to this
            // server (Reconnect again, or Connect) re-creates it.
            if restoreTask == nil { isRestoringSubscriptions = false }
            planRevision &+= 1
            throw error
        }
    }

    /// A manual reconnect of a reverse connection failed and its parameters
    /// are kept: the next Reconnect listens again.
    var resumesReverseConnect: Bool {
        client == nil && preservedReverse != nil && preservedPlan != nil && currentConfiguration != nil
    }

    /// Closes the connection on the user's request; a plan kept from a
    /// failed manual reconnect is dropped too.
    func disconnect() async {
        preservedPlan = nil
        preservedReverse = nil
        await closeConnection()
    }

    private func closeConnection() async {
        // Mark this teardown as intentional so the session callback's
        // reconnect path is suppressed for the resulting "session closed".
        userInitiatedDisconnect = true
        cancelRestoreWork()

        // Teardown blocks: stopAsyncProcessing() joins the worker thread,
        // disconnect() does a blocking network round-trip. Queued calls are
        // dropped first so the teardown never waits behind them.
        if let client {
            // Detach callbacks first so a synchronous "session closed" during
            // disconnect() — or any late data/event notification — can't mutate
            // the state we are about to reset.
            Self.detachCallbacks(from: client)
            executor?.invalidate()
            await BridgeExecutor.teardown {
                client.stopAsyncProcessing()
                client.disconnect()
            }
        }

        let hadClient = client != nil
        client = nil
        executor = nil
        recordingPausedByOutage = false
        await enqueueRecording { service in
            await service.flushPersistBuffer()
            let record = service.connectionRecordId
            service.connectionRecordId = nil
            if let session = service.recordingSessionId {
                if hadClient {
                    await service.database.saveLogEntry(category: .connection,
                                                              message: String(localized: "Disconnected"), session: session)
                }
                // Cleared after the end is written, so the session list never
                // shows it ended while it still counts as recording.
                await service.database.endSession(session, reason: .disconnected)
                service.recordingSessionId = nil
            }
            // Without a recording endSession leaves the record alone.
            await service.database.markConnectionEnded(record, reason: .disconnected)
        }.value

        // State reset back on the MainActor. A pending save of the marked
        // nodes is written while the URL is still known.
        flushLoggedNodesSave()
        resetHiddenMonitoring()
        // A manual reconnect brings the UI's watches back; otherwise they end.
        if preservedPlan == nil { finishWatches() }
        serverState = nil
        serverShutdown = nil
        currentEndpointUrl = nil
        reverseParameters = nil
        loggedNodeIds = []
        typeRegistry.reset()

        connectionState = .disconnected
        // A manual reconnect keeps consumers in "restoring" through the gap.
        if preservedPlan == nil { isRestoringSubscriptions = false }
        serverInfo = nil
        namespaceArray = []
        serverCapabilities = ServerCapabilities()
        plan = []
        sessionRefreshNamespaces = nil
        sessionGenerationDue = false
        subscriptions = []
        positionIndex = nil
        adjustDefaultSubscription(nil)
        pendingRestore = []
        planRevision += 1
        recentDataChanges = []
        latestDataChanges = []
        recentEvents = []
        latestEvents = []
        monitoredItemNodeNames = [:]
        clientHandleToKey = [:]
        uncommittedValues = [:]
        nextClientHandle = 1

        // Clear reconnect bookkeeping so a prior transient-drop indicator does
        // not linger as a false "Reconnecting…" after an intentional disconnect.
        isReconnecting = false
        reconnectAttempts = 0
        lastConnectivityMessage = nil
        lastReconnectError = nil
        isReconnectStopped = false
        nextReconnectAt = nil
        disconnectedSince = nil
    }

    /// Skips the wait of the automatic reconnect (also after it stopped on a
    /// permanent error); the subscriptions are kept.
    func retryReconnectNow() {
        guard let client, !connectionState.isConnected else { return }
        nextReconnectAt = nil
        isReconnectStopped = false
        if !isReconnecting {
            isReconnecting = true
            disconnectedSince = disconnectedSince ?? .now
        }
        client.retryReconnect()
    }

    var isConnected: Bool {
        connectionState.isConnected
    }

    /// The status text plus the most telling lines of open62541's log (the
    /// last few; the full text stays in `lastConnectDiagnostics`).
    nonisolated static func connectFailureMessage(_ message: String, diagnostics: String,
                                                  maxLines: Int = 3, maxLength: Int = 400) -> String {
        let lines = diagnostics.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !message.contains($0) }
        guard !lines.isEmpty else { return message }
        var detail = lines.suffix(maxLines).joined(separator: "\n")
        if detail.count > maxLength { detail = String(detail.prefix(maxLength)) + "…" }
        return message + "\n" + detail
    }

    /// open62541 log lines of this connection newer than `sequence` (the
    /// newest `maxEntries`, 0 = all kept); empty without a client.
    func communicationLog(after sequence: UInt64 = 0, maxEntries: Int = 0) -> [OPCLogEntry] {
        // Lock-free read of the client's own log; never queued behind a call.
        client?.communicationLog(afterSequence: sequence, maxEntries: UInt(max(maxEntries, 0))) ?? []
    }

    /// Minimum level kept in the communication log (default Info).
    func setCommunicationLogLevel(_ level: OPCLogLevel) {
        client?.setCommunicationLogLevel(level)
    }

    /// A client exists: connected, or reconnecting with its subscriptions kept.
    var hasClient: Bool { client != nil }

    var endpointUrl: String? {
        currentEndpointUrl
    }

    // Bridge calls

    /// The connected client and its executor.
    private struct Channel: Sendable {
        let client: OPCUAClient
        let executor: BridgeExecutor

        func call<T: Sendable>(_ body: @escaping @Sendable (OPCUAClient) throws -> T) async throws -> T {
            let client = client
            return try await executor.run { try body(client) }
        }
    }

    private func channel() throws(OPCUAError) -> Channel {
        guard let client, let executor else { throw .notConnected }
        return Channel(client: client, executor: executor)
    }

    /// Runs a bridge call on the connection's queue; failures become `failure`
    /// with the explained status, cancellation stays `CancellationError`.
    private func perform<T: Sendable>(_ failure: (String) -> OPCUAError,
                                      _ body: @escaping @Sendable (OPCUAClient) throws -> T) async throws -> T {
        let channel = try channel()
        do {
            return try await channel.call(body)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw failure(OPCUAError.describe(error))
        }
    }

    // Discovery

    /// Validates a discovery URL (allows both OPC UA and HTTP schemes for discovery)
    private static func validateDiscoveryUrl(_ url: String) throws {
        guard !url.isEmpty else {
            throw OPCUAError.discoveryFailed(String(localized: "Discovery URL cannot be empty"))
        }

        // Discovery can use opc.tcp://, opc.https://, or http:// for LDS
        let validSchemes = ["opc.tcp://", "opc.https://", "http://", "https://"]
        let hasValidScheme = validSchemes.contains { url.lowercased().hasPrefix($0) }

        guard hasValidScheme else {
            throw OPCUAError.discoveryFailed(String(localized: "Invalid URL scheme for discovery"))
        }

        // Basic sanitization
        let dangerousChars = CharacterSet(charactersIn: "\"'<>|&;")
        if url.rangeOfCharacter(from: dangerousChars) != nil {
            throw OPCUAError.discoveryFailed(String(localized: "URL contains invalid characters"))
        }
    }

    static func discoverEndpoints(at url: String) async throws -> [OPCUAEndpoint] {
        try validateDiscoveryUrl(url)

        do {
            // GetEndpoints is a blocking round-trip; it runs on the discovery queue.
            let endpoints = try await BridgeExecutor.discovery.run {
                try OPCUAClient.getEndpointsForUrl(url)
            }
            return endpoints.map { OPCUAEndpoint(from: $0) }
        } catch let error as OPCUAError {
            throw error
        } catch {
            throw OPCUAError.discoveryFailed(OPCUAError.describe(error))
        }
    }

    /// FindServers at a discovery URL (an LDS or a server itself): every
    /// application it knows, with its type and discovery URLs.
    static func findServers(at url: String) async throws -> [DiscoveredServer] {
        try validateDiscoveryUrl(url)
        do {
            let apps = try await BridgeExecutor.discovery.run {
                try OPCUAClient.findServers(atUrl: url)
            }
            return apps.map {
                DiscoveredServer(name: $0.applicationName.text, applicationUri: $0.applicationUri,
                                 productUri: $0.productUri ?? "",
                                 kind: DiscoveredServer.Kind(rawValue: $0.applicationType) ?? .server,
                                 discoveryUrls: $0.discoveryUrls)
            }
        } catch {
            throw OPCUAError.discoveryFailed(OPCUAError.describe(error))
        }
    }

    /// FindServersOnNetwork at an LDS-ME. An empty list when the discovery
    /// server has no multicast extension (BadServiceUnsupported).
    static func findServersOnNetwork(at url: String) async throws -> [NetworkServerRecord] {
        try validateDiscoveryUrl(url)
        do {
            let records = try await BridgeExecutor.discovery.run {
                try OPCUAClient.findServersOnNetwork(atUrl: url)
            }
            return records.map {
                NetworkServerRecord(recordId: $0.recordId, serverName: $0.serverName,
                                    discoveryUrl: $0.discoveryUrl, capabilities: $0.serverCapabilities)
            }
        } catch {
            if OPCUAStatusCode(error: error)?.code == 0x800B0000 { return [] }
            throw OPCUAError.discoveryFailed(OPCUAError.describe(error))
        }
    }

    // Browse Operations

    func browseRootNodes() async throws -> [OPCUAReferenceDescription] {
        try await browseChildren(of: .objects)
    }

    // Browse/Read operations call into the synchronous ObjC++/C++ bridge,
    // which blocks until the server responds. They run on the connection's
    // queue (BridgeExecutor) so neither the MainActor nor the cooperative
    // pool waits; the cheap ObjC→Swift conversion happens back here.

    func browseChildren(of nodeId: OPCUANodeId) async throws -> [OPCUAReferenceDescription] {
        let objcId = nodeId.toObjC()
        let references = try await perform(OPCUAError.browseFailed) { try $0.browseChildren(of: objcId) }
        return references.map { OPCUAReferenceDescription(from: $0) }
    }

    func browseAllReferences(of nodeId: OPCUANodeId, direction: OPCBrowseDirection = .both) async throws -> [OPCUAReferenceDescription] {
        let objcId = nodeId.toObjC()
        let references = try await perform(OPCUAError.browseFailed) {
            try $0.browseReferences(of: objcId, direction: direction)
        }
        return references.map { OPCUAReferenceDescription(from: $0) }
    }

    /// Browse one reference type in one direction, following continuation
    /// points (capped at `limit` references; the bridge releases the
    /// continuation point it stops at, so the server never runs out of them).
    func browse(_ nodeId: OPCUANodeId, referenceType: OPCUANodeId,
                direction: OPCBrowseDirection = .forward, includeSubtypes: Bool = true,
                limit: Int = 5000) async throws -> [OPCUAReferenceDescription] {
        try await browseLimited(nodeId, referenceType: referenceType, direction: direction,
                                includeSubtypes: includeSubtypes, limit: limit).references
    }

    /// `browse` plus whether the result was cut at `limit` ("more than N").
    func browseLimited(_ nodeId: OPCUANodeId, referenceType: OPCUANodeId,
                       direction: OPCBrowseDirection = .forward, includeSubtypes: Bool = true,
                       limit: Int = 5000) async throws -> (references: [OPCUAReferenceDescription], truncated: Bool) {
        let objcId = nodeId.toObjC()
        let objcType = referenceType.toObjC()
        let result = try await perform(OPCUAError.browseFailed) { client in
            // The description is a mutable builder: build it where it is used.
            let desc = OPCBrowseDescription(nodeId: objcId)
            desc.browseDirection = direction
            desc.referenceTypeId = objcType
            desc.includeSubtypes = includeSubtypes
            return try client.browseAll(desc, maxReferences: UInt(max(limit, 0)))
        }
        return (result.references.map { OPCUAReferenceDescription(from: $0) }, result.truncated)
    }

    /// Browse many nodes at once: one Browse request per chunk of the
    /// server's MaxNodesPerBrowse (100 when it reports none), continuation
    /// points of a chunk drained with batched BrowseNext, at most
    /// `limitPerNode` references per node (0 = all; the point a node stops
    /// at is released and `truncated` set). Results are 1:1 with `nodes`: a
    /// node the server rejects (BadNodeIdUnknown …) fails alone. A node that
    /// got BadNoContinuationPoints (the server ran out of them) is browsed
    /// once more on its own. When the whole call fails (not connected,
    /// timeout) every slot carries that error; cancellation too. Runs on the
    /// connection's queue, like `browseLimited`.
    func browseMultiple(_ nodes: [OPCUANodeId], referenceType: OPCUANodeId = .hierarchicalReferences,
                        direction: OPCBrowseDirection = .forward, includeSubtypes: Bool = true,
                        limitPerNode: Int) async -> [Result<(references: [OPCUAReferenceDescription], truncated: Bool), OPCUAError>] {
        guard !nodes.isEmpty else { return [] }
        let objcIds = nodes.map { $0.toObjC() }
        let objcType = referenceType.toObjC()
        let limit = UInt32(clamping: max(limitPerNode, 0))
        let chunk = serverCapabilities.operationLimits.maxNodesPerBrowse
        let results: [OPCBrowseResult]
        do {
            results = try await perform(OPCUAError.browseFailed) { client in
                // Mutable builders: made where they are used.
                let descriptions = objcIds.map { id -> OPCBrowseDescription in
                    let desc = OPCBrowseDescription(nodeId: id)
                    desc.browseDirection = direction
                    desc.referenceTypeId = objcType
                    desc.includeSubtypes = includeSubtypes
                    return desc
                }
                // Pages of `limit`: the server never sends more than is kept.
                return try client.browseMultiple(descriptions, maxReferencesPerNode: limit, maxTotalPerNode: limit,
                                                 maxNodesPerBrowse: chunk)
            }
        } catch {
            let failure = error as? OPCUAError ?? .browseFailed(OPCUAError.describe(error))
            return nodes.map { _ in .failure(failure) }
        }
        guard results.count == nodes.count else {
            let failure = OPCUAError.browseFailed(String(localized: "The server returned an unexpected number of results."))
            return nodes.map { _ in .failure(failure) }
        }
        var outcomes: [Result<(references: [OPCUAReferenceDescription], truncated: Bool), OPCUAError>] = []
        outcomes.reserveCapacity(results.count)
        for (node, result) in zip(nodes, results) {
            let status = OPCUAStatusCode(code: result.status.code)
            if status.code & 0xFFFF_0000 == 0x804B_0000 {
                // BadNoContinuationPoints: alone it gets the server's attention.
                do {
                    let single = try await browseLimited(node, referenceType: referenceType, direction: direction,
                                                         includeSubtypes: includeSubtypes, limit: limitPerNode)
                    outcomes.append(.success(single))
                } catch {
                    outcomes.append(.failure(error as? OPCUAError ?? .browseFailed(OPCUAError.describe(error))))
                }
            } else if status.isBad {
                outcomes.append(.failure(.browseFailed(status.explained)))
            } else {
                outcomes.append(.success((result.references.map { OPCUAReferenceDescription(from: $0) }, result.truncated)))
            }
        }
        return outcomes
    }

    /// TranslateBrowsePathsToNodeIds: follows `segments` (BrowseNames, over
    /// HierarchicalReferences and subtypes, forward) from `start`. Returns the
    /// node reached after each segment, so a tree can expand the path: the
    /// last element is the target (the first one when the server reports
    /// several). All prefixes go in one request (chunked by the server's
    /// MaxNodesPerTranslateBrowsePathsToNodeIds). Throws
    /// `OPCUAError.browseFailed` naming the first segment that does not
    /// resolve (BadNoMatch …).
    func translateBrowsePath(start: OPCUANodeId, segments: [OPCUAQualifiedName]) async throws -> [OPCUANodeId] {
        guard !segments.isEmpty else { return [] }
        let objcStart = start.toObjC()
        let paths = (1...segments.count).map { length in segments.prefix(length).map { $0.toObjC() } }
        let maxPerCall = serverCapabilities.operationLimits.maxNodesPerTranslateBrowsePaths
        let results = try await perform(OPCUAError.browseFailed) {
            try $0.translateBrowsePaths(from: objcStart, paths: paths, maxPerCall: maxPerCall)
        }
        guard results.count == segments.count else {
            throw OPCUAError.browseFailed(String(localized: "The server returned an unexpected number of results."))
        }
        var nodes: [OPCUANodeId] = []
        nodes.reserveCapacity(segments.count)
        for (segment, result) in zip(segments, results) {
            let status = OPCUAStatusCode(code: result.status.code)
            guard !status.isBad, let first = result.targets.first else {
                throw OPCUAError.browseFailed(String(localized: "No node \"\(segment.description)\": \(status.explained)"))
            }
            nodes.append(OPCUANodeId(from: first))
        }
        return nodes
    }

    // Read Operations

    /// Read any attribute (e.g. 23 = DataTypeDefinition, 3 = BrowseName).
    func readAttribute(_ attributeId: UInt32, of nodeId: OPCUANodeId) async throws -> OPCUADataValue {
        let objcId = nodeId.toObjC()
        let dataValue = try await perform(OPCUAError.readFailed) { try $0.readAttribute(attributeId, ofNode: objcId) }
        return OPCUADataValue(from: dataValue)
    }

    /// One batched Read for several attributes of many nodes; one row per node.
    /// Split into several requests when the server reports MaxNodesPerRead.
    func readAttributes(_ attributeIds: [UInt32], of nodeIds: [OPCUANodeId]) async throws -> [[OPCUADataValue]] {
        _ = try channel()
        guard !nodeIds.isEmpty, !attributeIds.isEmpty else { return [] }
        let width = attributeIds.count
        let limit = Int(serverCapabilities.operationLimits.maxNodesPerRead)
        let nodesPerRequest = limit > 0 ? max(1, limit / width) : nodeIds.count
        let attrs = attributeIds.map { NSNumber(value: $0) }
        var rows: [[OPCUADataValue]] = []
        rows.reserveCapacity(nodeIds.count)
        for start in stride(from: 0, to: nodeIds.count, by: nodesPerRequest) {
            let objcIds = nodeIds[start..<min(start + nodesPerRequest, nodeIds.count)].map { $0.toObjC() }
            let flat = try await perform(OPCUAError.readFailed) { try $0.readAttributes(attrs, ofNodes: objcIds) }
            guard flat.count == objcIds.count * width else {
                throw OPCUAError.readFailed(String(localized: "The server returned an unexpected number of results."))
            }
            let values = flat.map { OPCUADataValue(from: $0) }
            rows += stride(from: 0, to: values.count, by: width).map { Array(values[$0..<$0 + width]) }
        }
        return rows
    }

    func readValue(of nodeId: OPCUANodeId) async throws -> OPCUADataValue {
        let objcId = nodeId.toObjC()
        let dataValue = try await perform(OPCUAError.readFailed) { try $0.readValue(ofNode: objcId) }
        return OPCUADataValue(from: dataValue)
    }

    /// Read a slice of a value (NumericRange, e.g. "0:65535"). A range past the
    /// end comes back as a data value with BadIndexRangeNoData, not an error.
    func readValue(of nodeId: OPCUANodeId, indexRange: String) async throws -> OPCUADataValue {
        let objcId = nodeId.toObjC()
        let dataValue = try await perform(OPCUAError.readFailed) {
            try $0.readValue(ofNode: objcId, indexRange: indexRange)
        }
        return OPCUADataValue(from: dataValue)
    }

    /// Reads a ByteString value larger than one response allows (1.03 type
    /// dictionaries beyond MaxByteStringLength) in slices of `chunkSize` bytes
    /// until the server reports the end. nil when the value is no ByteString.
    func readByteStringInChunks(of nodeId: OPCUANodeId, chunkSize: Int, maxTotal: Int = 64 << 20) async throws -> Data? {
        let size = max(chunkSize, 1024)
        var data = Data()
        var start = 0
        while start < maxTotal {
            let value = try await readValue(of: nodeId, indexRange: "\(start):\(start + size - 1)")
            // BadIndexRangeNoData: the previous slice was the last one.
            if value.status.code & 0xFFFF_0000 == 0x8037_0000 { break }
            guard !value.status.isBad else {
                throw OPCUAError.readFailed(value.status.explained)
            }
            guard case .byteString(let slice) = value.value.typedValue else {
                return start == 0 ? nil : data
            }
            data.append(slice)
            if slice.count < size { break }
            start += size
        }
        return data
    }

    func readValues(of nodeIds: [OPCUANodeId]) async throws -> [OPCUADataValue] {
        // Attribute 13 = Value.
        try await readAttributes([13], of: nodeIds).map { $0[0] }
    }

    func readNodeInfo(of nodeId: OPCUANodeId) async throws -> OPCUANodeInfo {
        let objcId = nodeId.toObjC()
        let nodeInfo = try await perform(OPCUAError.readFailed) { try $0.readNodeInfo(objcId) }
        return OPCUANodeInfo(from: nodeInfo)
    }

    // Write Operations

    func writeValue(_ value: OPCUAVariant, to nodeId: OPCUANodeId) async throws {
        try ensureWritable()
        let channel = try channel()
        let objcId = nodeId.toObjC()
        do {
            let objcValue = try value.toObjC()
            try await channel.call { try $0.writeValue(objcValue, toNode: objcId) }
            await logWrite(nodeId: nodeId, value: value, succeeded: true, status: "Good")
        } catch let error as CancellationError {
            throw error
        } catch {
            await logWrite(nodeId: nodeId, value: value, succeeded: false,
                           status: OPCUAStatusCode(error: error)?.name ?? error.localizedDescription)
            throw OPCUAError.writeFailed(OPCUAError.describe(error))
        }
    }

    private func logWrite(nodeId: OPCUANodeId, value: OPCUAVariant, succeeded: Bool, status: String) async {
        guard persistToDatabase else { return }
        await database.saveWrite(
            nodeId: nodeId.toString(), displayName: displayName(for: nodeId) ?? nodeId.toString(),
            value: typeRegistry.persistDescription(value.typedValue), dataType: value.builtinType.displayName,
            succeeded: succeeded, status: status, session: recordingSessionId)
    }

    /// Name a monitored item was registered with, if any.
    private func displayName(for nodeId: OPCUANodeId) -> String? {
        for subscription in subscriptions {
            if let item = subscription.monitoredItems.first(where: { $0.nodeId == nodeId }) {
                return item.displayName
            }
        }
        return nil
    }

    // Change logging

    func isLogged(_ nodeId: OPCUANodeId) -> Bool {
        loggedNodeIds.contains(nodeId.toString())
    }

    /// Mark a node for change logging. Changes are recorded while the node
    /// is monitored and recording is on.
    func setLogging(_ enabled: Bool, for nodeId: OPCUANodeId) {
        setLogging(enabled, for: [nodeId])
    }

    /// Marks or unmarks many nodes at once: `loggedNodeIds` changes (and
    /// publishes) once, and the per-server list is saved once, 0.5 s later
    /// (a disconnect writes a pending save at once).
    func setLogging(_ enabled: Bool, for nodeIds: [OPCUANodeId]) {
        guard !nodeIds.isEmpty else { return }
        var updated = loggedNodeIds
        let keys = nodeIds.map { $0.toString() }
        if enabled { updated.formUnion(keys) } else { updated.subtract(keys) }
        guard updated != loggedNodeIds else { return }
        loggedNodeIds = updated
        scheduleLoggedNodesSave()
    }

    private func scheduleLoggedNodesSave() {
        guard let url = currentEndpointUrl else { return }
        loggedNodesSaveTask?.cancel()
        loggedNodesSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled, self.currentEndpointUrl == url else { return }
            self.loggedNodesSaveTask = nil
            self.saveLoggedNodes()
        }
    }

    /// Writes a pending save now (disconnect, tests).
    func flushLoggedNodesSave() {
        guard let task = loggedNodesSaveTask else { return }
        task.cancel()
        loggedNodesSaveTask = nil
        saveLoggedNodes()
    }

    private static let loggedNodesKey = "loggedNodesByServer"

    private func loadLoggedNodes(for url: String) {
        let all = defaults.dictionary(forKey: Self.loggedNodesKey) as? [String: [String]] ?? [:]
        loggedNodeIds = Set(all[url] ?? [])
    }

    private func saveLoggedNodes() {
        guard let url = currentEndpointUrl else { return }
        var all = defaults.dictionary(forKey: Self.loggedNodesKey) as? [String: [String]] ?? [:]
        all[url] = loggedNodeIds.sorted()
        defaults.set(all, forKey: Self.loggedNodesKey)
    }

    private func shouldPersist(_ change: OPCUADataChange) -> Bool {
        persistToDatabase && (!logOnlyMarkedNodes || loggedNodeIds.contains(change.nodeId.toString()))
    }

    private func logEntry(_ category: SessionEntry.Kind, _ message: String, details: String = "") {
        guard persistToDatabase else { return }
        // Re-creating dozens of items after a reconnect is one log line, not dozens.
        if isRestoringSubscriptions && category == .subscription { return }
        let session = recordingSessionId
        Task { [database] in await database.saveLogEntry(category: category, message: message, details: details, session: session) }
    }

    // Recording

    /// Recording start/stop, connect and disconnect run one after another, so
    /// quick toggles never leave a second open session behind.
    @discardableResult
    private func enqueueRecording(_ operation: @escaping @MainActor (OPCUAService) async -> Void) -> Task<Void, Never> {
        let previous = recordingTask
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await operation(self)
        }
        recordingTask = task
        return task
    }

    /// Brings the recording session in line with the current state (read
    /// when the step runs, not when it was queued).
    private func applyRecordingState(announce: Bool) async {
        let wanted = persistToDatabase && client != nil && !recordingPausedByOutage
        if wanted, recordingSessionId == nil, let url = currentEndpointUrl {
            guard let session = await database.startSession(endpointUrl: url,
                                                                          connection: connectionRecordId) else { return }
            // Toggled off or disconnected while the session was created.
            guard persistToDatabase, client != nil, !recordingPausedByOutage, currentEndpointUrl == url else {
                await database.endSession(session, reason: client == nil ? .disconnected : .recordingStopped)
                return
            }
            recordingSessionId = session
            // A connection that began without recording gets its record now.
            if connectionRecordId == nil {
                connectionRecordId = await recordConnectionStart(url: url, session: session)
            }
            if announce {
                await database.saveLogEntry(category: .note, message: String(localized: "Recording started"),
                                                          session: session)
            }
        } else if !wanted, let session = recordingSessionId {
            await flushPersistBuffer()
            recordingSessionId = nil
            if announce {
                await database.saveLogEntry(category: .note, message: String(localized: "Recording stopped"),
                                                          session: session)
            }
            // Only the recording stopped: the connection record stays open.
            await database.endSession(session, reason: .recordingStopped)
        }
    }

    /// connection_history row for this connection (the username is hashed by
    /// the database, never stored in plain text).
    private func recordConnectionStart(url: String, session: Int64?) async -> Int64? {
        guard let configuration = currentConfiguration else { return nil }
        let user = configuration.authType == .userPassword ? configuration.username : nil
        return await database.saveConnectionStart(
            endpointUrl: url, securityMode: configuration.securityMode.persistedName,
            securityPolicy: configuration.securityPolicy, username: user, session: session)
    }

    /// The automatic reconnect gave up: the recording and the connection
    /// record end as "lost". Both start again when a session is back.
    /// Internal for tests (the trigger is a session event).
    func endRecordingAfterOutage() {
        guard !recordingPausedByOutage else { return }
        recordingPausedByOutage = true
        enqueueRecording { service in
            await service.flushPersistBuffer()
            let record = service.connectionRecordId
            service.connectionRecordId = nil
            if let session = service.recordingSessionId {
                await service.database.endSession(session, reason: .connectionLost)
                service.recordingSessionId = nil
            }
            await service.database.markConnectionEnded(record, reason: .connectionLost)
        }
    }

    /// A session is back after the reconnect had given up.
    func resumeRecordingAfterOutage() {
        guard recordingPausedByOutage else { return }
        recordingPausedByOutage = false
        enqueueRecording { service in
            await service.applyRecordingState(announce: false)
        }
    }

    /// Data changes are written in batches (one transaction per flush) instead
    /// of one database task per publish.
    private func enqueuePersist(_ changes: [OPCUADataChange]) {
        guard !changes.isEmpty, let session = recordingSessionId else { return }
        if session != persistBufferSession, !persistBuffer.isEmpty {
            let batch = persistBuffer
            let previous = persistBufferSession
            persistBuffer = []
            let registry = typeRegistry
            Task { [database] in
                await database.saveDataChanges(batch, session: previous,
                                                             describe: { registry.persistDescription($0) })
            }
        }
        persistBufferSession = session
        persistBuffer += changes
        guard persistFlushTask == nil else { return }
        persistFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            await self?.flushPersistBuffer()
        }
    }

    private func flushPersistBuffer() async {
        persistFlushTask?.cancel()
        persistFlushTask = nil
        guard !persistBuffer.isEmpty else { return }
        let batch = persistBuffer
        let session = persistBufferSession
        persistBuffer = []
        let registry = typeRegistry
        await database.saveDataChanges(batch, session: session,
                                                     describe: { registry.persistDescription($0) })
    }

    // Method Calls

    func getMethodInfo(methodId: OPCUANodeId, objectId: OPCUANodeId) async throws -> OPCUAMethodInfo {
        let mId = methodId.toObjC(), oId = objectId.toObjC()
        let methodInfo = try await perform(OPCUAError.methodCallFailed) { try $0.getMethodInfo(mId, onObject: oId) }
        return OPCUAMethodInfo(from: methodInfo)
    }

    /// Calls a method; throws only when the call or the method failed (Bad).
    /// Uncertain and GoodX results return their outputs.
    func callMethod(methodId: OPCUANodeId, objectId: OPCUANodeId, arguments: [OPCUAVariant]) async throws -> [OPCUAVariant] {
        try await callMethodDetailed(methodId: methodId, objectId: objectId, arguments: arguments).outputs
    }

    /// Like `callMethod`, plus the method's status and the input argument
    /// results, so an Uncertain result can be shown as such.
    func callMethodDetailed(methodId: OPCUANodeId, objectId: OPCUANodeId,
                            arguments: [OPCUAVariant]) async throws -> MethodCallOutcome {
        if !Self.isAllowedWhenReadOnly(methodId) { try ensureWritable() }
        let channel = try channel()
        let mId = methodId.toObjC(), oId = objectId.toObjC()
        let inputDesc = arguments.map { $0.description }.joined(separator: ", ")
        do {
            let objcArgs = try arguments.map { argument throws(OPCUAVariant.ConversionError) in try argument.toObjC() }
            let result = try await channel.call { try $0.callMethod(mId, onObject: oId, withArguments: objcArgs) }

            let outputs = result.outputArguments.map { OPCUAVariant(from: $0) }
            let status = OPCUAStatusCode(code: result.status.code)
            let inputResults = result.inputArgumentResults.map { OPCUAStatusCode(code: $0.code) }
            await logMethodCall(methodId: methodId, objectId: objectId,
                                input: inputDesc,
                                output: outputs.map { $0.description }.joined(separator: ", "),
                                status: status.name,
                                succeeded: !status.isBad)

            if status.isBad {
                // Name, code and reason, plus which argument the server rejected.
                var message = status.explained
                let rejected = result.inputArgumentResults.enumerated()
                    .filter { $0.element.code & 0x8000_0000 != 0 }
                    .map { String(localized: "argument \($0.offset + 1): \(OPCUAStatusCode(code: $0.element.code).explained)") }
                if !rejected.isEmpty {
                    message += "\n" + rejected.joined(separator: "\n")
                }
                throw OPCUAError.methodCallFailed(message)
            }

            return MethodCallOutcome(status: status, outputs: outputs, inputArgumentResults: inputResults)
        } catch let error as OPCUAError {
            throw error
        } catch let error as CancellationError {
            throw error
        } catch {
            await logMethodCall(methodId: methodId, objectId: objectId,
                                input: inputDesc, output: "",
                                status: OPCUAStatusCode(error: error)?.name ?? error.localizedDescription,
                                succeeded: false)
            throw OPCUAError.methodCallFailed(OPCUAError.describe(error))
        }
    }

    /// Acknowledge (confirm=false) or Confirm (confirm=true) an alarm condition.
    func acknowledgeCondition(_ event: OPCUAEvent, comment: String, confirm: Bool) async throws {
        try ensureWritable()
        guard let conditionId = event.conditionId, let eventId = event.eventId else {
            throw OPCUAError.operationFailed(String(localized: "Event carries no acknowledgeable condition"))
        }
        let objcId = conditionId.toObjC()
        try await perform(OPCUAError.methodCallFailed) {
            try $0.acknowledgeCondition(objcId, eventId: eventId, comment: comment, confirm: confirm)
        }
    }

    /// A&C: add a comment to a condition (no state change).
    func addConditionComment(_ event: OPCUAEvent, comment: String) async throws {
        try ensureWritable()
        guard let conditionId = event.conditionId, let eventId = event.eventId else {
            throw OPCUAError.operationFailed(String(localized: "Event carries no condition"))
        }
        let objcId = conditionId.toObjC()
        try await perform(OPCUAError.methodCallFailed) {
            try $0.addConditionComment(objcId, eventId: eventId, comment: comment)
        }
    }

    /// A&C: enable or disable a condition.
    func setConditionEnabled(_ event: OPCUAEvent, enable: Bool) async throws {
        try ensureWritable()
        guard let conditionId = event.conditionId else {
            throw OPCUAError.operationFailed(String(localized: "Event carries no condition"))
        }
        let objcId = conditionId.toObjC()
        try await perform(OPCUAError.methodCallFailed) { try $0.setConditionEnabled(objcId, enable: enable) }
    }

    /// A&C: shelving. action 1 = OneShotShelve, 2 = TimedShelve (duration ms), else Unshelve.
    func shelveCondition(_ event: OPCUAEvent, action: Int32, duration: Double = 0) async throws {
        try ensureWritable()
        guard let conditionId = event.conditionId else {
            throw OPCUAError.operationFailed(String(localized: "Event carries no condition"))
        }
        let objcId = conditionId.toObjC()
        try await perform(OPCUAError.methodCallFailed) {
            try $0.shelveCondition(objcId, action: action, duration: duration)
        }
    }

    private func logMethodCall(methodId: OPCUANodeId, objectId: OPCUANodeId,
                               input: String, output: String,
                               status: String, succeeded: Bool) async {
        guard persistToDatabase else { return }
        await database.saveMethodCall(
            timestamp: Date(),
            methodNodeId: methodId.toString(),
            objectNodeId: objectId.toString(),
            methodName: "",
            inputArguments: input,
            outputArguments: output,
            statusCode: status,
            succeeded: succeeded,
            session: recordingSessionId)
    }

    // History Read

    /// Server-side history read via UA_Client_HistoryRead_raw. Available when
    /// the linked open62541 is built with `UA_ENABLE_HISTORIZING=ON`.
    func readHistoryRaw(
        nodeId: OPCUANodeId,
        startTime: Date,
        endTime: Date,
        maxValues: UInt32 = 1000
    ) async throws -> [OPCUADataValue] {
        try await readHistoryRawResult(nodeId: nodeId, startTime: startTime, endTime: endTime,
                                       maxValues: maxValues).values
    }

    /// Raw history plus whether the server has more in the range (the limit
    /// was reached or the read was cancelled): "Load more" continues after
    /// the last timestamp. Cancelling the task stops the read after its
    /// current page and returns what arrived so far.
    func readHistoryRawResult(
        nodeId: OPCUANodeId,
        startTime: Date,
        endTime: Date,
        maxValues: UInt32 = 1000
    ) async throws -> (values: [OPCUADataValue], moreDataAvailable: Bool) {
        let objcId = nodeId.toObjC()
        let result = try await cancellingHistoryRead { token in
            try await self.perform(OPCUAError.operationFailed) {
                try $0.readHistoryRaw(forNode: objcId, startTime: startTime, endTime: endTime, maxValues: maxValues,
                                      cancelToken: token)
            }
        }
        return (result.values.map { OPCUADataValue(from: $0 as OPCDataValue?) }, result.moreDataAvailable)
    }

    /// Server-side historical events (HistoryRead with ReadEventDetails).
    func readHistoryEvents(
        nodeId: OPCUANodeId,
        startTime: Date,
        endTime: Date,
        maxEvents: UInt32 = 1000
    ) async throws -> [OPCUAEvent] {
        try await readHistoryEventsResult(nodeId: nodeId, startTime: startTime, endTime: endTime,
                                          maxEvents: maxEvents).events
    }

    /// Historical events plus whether more are available (see
    /// `readHistoryRawResult`). Events without a Time field have
    /// `hasTimestamp == false`.
    func readHistoryEventsResult(
        nodeId: OPCUANodeId,
        startTime: Date,
        endTime: Date,
        maxEvents: UInt32 = 1000
    ) async throws -> (events: [OPCUAEvent], moreDataAvailable: Bool) {
        let objcId = nodeId.toObjC()
        let result = try await cancellingHistoryRead { token in
            try await self.perform(OPCUAError.operationFailed) {
                try $0.readHistoryEvents(forNode: objcId, startTime: startTime, endTime: endTime, maxEvents: maxEvents,
                                         cancelToken: token)
            }
        }
        return (result.events.map { OPCUAEvent(from: $0) }, result.moreDataAvailable)
    }

    /// Task cancellation stops the blocking HistoryRead (it otherwise pages
    /// on until its limit). Only this read: its own token, so a history
    /// view in another window keeps paging.
    private func cancellingHistoryRead<T>(_ operation: (OPCHistoryCancelToken) async throws -> T) async throws -> T {
        let token = OPCHistoryCancelToken()
        return try await withTaskCancellationHandler {
            try await operation(token)
        } onCancel: {
            token.cancel()
        }
    }

    /// Stops every running history read of this connection (lock-free, not
    /// queued behind them), also those of other windows: they return what
    /// they have so far. Cancel the reading task to stop a single read.
    func cancelHistoryRead() {
        client?.cancelHistoryRead()
    }

    /// Insert a single value at `sourceTime` into a node's history (HistoryUpdate).
    func historyUpdateInsert(nodeId: OPCUANodeId, value: OPCUAVariant, sourceTime: Date) async throws {
        try ensureWritable()
        let objcId = nodeId.toObjC()
        let objcValue = try convert(value)
        try await perform(OPCUAError.operationFailed) {
            try $0.historyUpdateInsert(forNode: objcId, value: objcValue, sourceTime: sourceTime)
        }
    }

    /// Replace an existing value at `sourceTime` (HistoryUpdate).
    func historyUpdateReplace(nodeId: OPCUANodeId, value: OPCUAVariant, sourceTime: Date) async throws {
        try ensureWritable()
        let objcId = nodeId.toObjC()
        let objcValue = try convert(value)
        try await perform(OPCUAError.operationFailed) {
            try $0.historyUpdateReplace(forNode: objcId, value: objcValue, sourceTime: sourceTime)
        }
    }

    /// Delete raw history values in [startTime, endTime] (HistoryUpdate).
    func historyDeleteRaw(nodeId: OPCUANodeId, startTime: Date, endTime: Date) async throws {
        try ensureWritable()
        let objcId = nodeId.toObjC()
        try await perform(OPCUAError.operationFailed) {
            try $0.historyDeleteRaw(forNode: objcId, startTime: startTime, endTime: endTime)
        }
    }

    /// Deletes the values at exactly these source timestamps (HistoryUpdate
    /// DeleteAtTime). Statuses 1:1 with `times`: Good, or e.g.
    /// BadNoEntryExists for a time without a value. Throws for a Bad service
    /// or node status (BadHistoryOperationUnsupported …) and when read-only.
    @discardableResult
    func deleteHistoryAtTime(nodeId: OPCUANodeId, times: [Date]) async throws -> [OPCUAStatusCode] {
        try ensureWritable()
        guard !times.isEmpty else { return [] }
        let objcId = nodeId.toObjC()
        let statuses = try await perform(OPCUAError.operationFailed) {
            try $0.historyDeleteAtTime(forNode: objcId, times: times)
        }
        return statuses.map { OPCUAStatusCode(code: $0.code) }
    }

    /// Aggregated history (HistoryRead with ReadProcessedDetails): one value
    /// per `processingInterval` (seconds; 0 = one value for the whole range)
    /// computed by the server with `aggregate` and its default
    /// AggregateConfiguration. `moreDataAvailable` as for raw reads. Task
    /// cancellation stops only this read. Servers without aggregates fail
    /// with BadHistoryOperationUnsupported / BadAggregateNotSupported.
    func readHistoryProcessed(nodeId: OPCUANodeId, startTime: Date, endTime: Date,
                              processingInterval: TimeInterval, aggregate: HistoryAggregate,
                              maxValues: UInt32 = 1000) async throws -> (values: [OPCUADataValue], moreDataAvailable: Bool) {
        let objcId = nodeId.toObjC()
        let objcAggregate = aggregate.nodeId.toObjC()
        let intervalMs = processingInterval.isFinite ? max(processingInterval, 0) * 1000 : 0
        let result = try await cancellingHistoryRead { token in
            try await self.perform(OPCUAError.operationFailed) {
                try $0.readHistoryProcessed(forNode: objcId, startTime: startTime, endTime: endTime,
                                            processingInterval: intervalMs, aggregateType: objcAggregate,
                                            maxValues: maxValues, cancelToken: token)
            }
        }
        return (result.values.map { OPCUADataValue(from: $0 as OPCDataValue?) }, result.moreDataAvailable)
    }

    /// The bridge value, or a write error naming why it cannot be sent.
    private func convert(_ value: OPCUAVariant) throws(OPCUAError) -> OPCVariant {
        do {
            return try value.toObjC()
        } catch {
            throw .writeFailed(error.errorDescription ?? String(describing: error))
        }
    }

    // Remote NodeManagement

    @discardableResult
    func addObjectNode(parent: OPCUANodeId, requestedId: OPCUANodeId?, browseName: String,
                       browseNameNs: UInt16, displayName: String) async throws -> OPCUANodeId {
        try ensureWritable()
        let channel = try channel()
        let objcParent = parent.toObjC()
        let objcReq = requestedId?.toObjC()
        let new = try await channel.call {
            try $0.addObjectNodeOnServer(withParent: objcParent, requestedId: objcReq, browseName: browseName,
                                         browseNameNamespace: browseNameNs, displayName: displayName)
        }
        noteAddressSpaceChanged()
        return OPCUANodeId(from: new)
    }

    @discardableResult
    func addVariableNode(parent: OPCUANodeId, requestedId: OPCUANodeId?, browseName: String,
                         browseNameNs: UInt16, displayName: String,
                         dataType: OPCUANodeId?, value: OPCUAVariant) async throws -> OPCUANodeId {
        try ensureWritable()
        let channel = try channel()
        let objcParent = parent.toObjC()
        let objcReq = requestedId?.toObjC()
        let objcDataType = dataType?.toObjC()
        let objcValue = try convert(value)
        let new = try await channel.call {
            try $0.addVariableNodeOnServer(withParent: objcParent, requestedId: objcReq, browseName: browseName,
                                           browseNameNamespace: browseNameNs, displayName: displayName,
                                           dataType: objcDataType, value: objcValue)
        }
        noteAddressSpaceChanged()
        return OPCUANodeId(from: new)
    }

    func deleteNode(_ nodeId: OPCUANodeId, deleteTargetReferences: Bool = true) async throws {
        try ensureWritable()
        let channel = try channel()
        let objcId = nodeId.toObjC()
        try await channel.call { try $0.deleteNode(onServer: objcId, deleteTargetReferences: deleteTargetReferences) }
        noteAddressSpaceChanged()
    }

    func addReferenceRemote(from source: OPCUANodeId, type: OPCUANodeId,
                            to target: OPCUANodeId, isForward: Bool) async throws {
        try ensureWritable()
        let channel = try channel()
        let objcSource = source.toObjC()
        let objcType = type.toObjC()
        let objcTarget = target.toObjC()
        try await channel.call {
            try $0.addReferenceOnServer(from: objcSource, type: objcType, to: objcTarget, isForward: isForward)
        }
        noteAddressSpaceChanged()
    }

    /// Methods that only read server state: allowed on a read-only connection
    /// (ConditionRefresh, ConditionRefresh2, GetMonitoredItems).
    nonisolated private static let readOnlySafeMethods: Set<OPCUANodeId> = [
        OPCUANodeId(numericId: 3875), OPCUANodeId(numericId: 12912), OPCUANodeId(numericId: 11492),
    ]

    /// True when a read-only connection still calls `methodId`. The one list
    /// the service enforces; menus use it so they never drift apart.
    nonisolated static func isAllowedWhenReadOnly(_ methodId: OPCUANodeId) -> Bool {
        readOnlySafeMethods.contains(methodId)
    }

    /// `OPCUAError.readOnly` when this connection must not change the server.
    private func ensureWritable() throws(OPCUAError) {
        if isReadOnly { throw .readOnly }
    }

    /// Query service (experimental). Returns instance NodeIds of `typeId`.
    func queryInstances(ofType typeId: OPCUANodeId, includeSubtypes: Bool = true,
                        maxResults: UInt32 = 1000) async throws -> [OPCUANodeId] {
        let channel = try channel()
        let objcType = typeId.toObjC()
        let result = try await channel.call {
            try $0.queryInstances(ofType: objcType, includeSubtypes: includeSubtypes, maxResults: maxResults)
        }
        return result.map { OPCUANodeId(from: $0) }
    }

    // Subscriptions

    func createSubscription(
        publishingInterval: Double = AppSettings.clampedPublishingInterval,
        lifetimeCount: UInt32 = AppSettings.defaultLifetimeCount,
        maxKeepAliveCount: UInt32 = AppSettings.defaultMaxKeepAliveCount,
        maxNotificationsPerPublish: UInt32 = 0,
        priority: UInt8 = 0,
        publishingEnabled: Bool = true
    ) async throws -> UInt32 {
        let publishingInterval = Self.clamped(publishingInterval, to: Self.publishingIntervalRange,
                                              fallback: AppSettings.clampedPublishingInterval)
        var spec = SubscriptionSpec(publishingInterval: publishingInterval, lifetimeCount: lifetimeCount,
                                    maxKeepAliveCount: maxKeepAliveCount,
                                    maxNotificationsPerPublish: maxNotificationsPerPublish,
                                    priority: priority, publishingEnabled: publishingEnabled)
        let created: OPCSubscriptionResult
        do {
            created = try await createSubscriptionOnServer(spec)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw OPCUAError.subscriptionFailed(OPCUAError.describe(error))
        }
        spec.liveId = created.subscriptionId
        spec.publishedId = created.subscriptionId
        spec.revisedPublishingInterval = created.revisedPublishingInterval
        spec.revisedLifetimeCount = created.revisedLifetimeCount
        spec.revisedMaxKeepAliveCount = created.revisedMaxKeepAliveCount
        plan.append(spec)
        subscriptions.append(Self.liveSubscription(spec, previous: [:]))
        planChanged()
        logEntry(.subscription, String(localized: "Subscription \(created.subscriptionId) created"),
                 details: "publishingInterval=\(publishingInterval) (revised \(created.revisedPublishingInterval))")
        restoreRememberedDefaultSubscription()
        return created.subscriptionId
    }

    /// CreateSubscription with the spec's requested parameters (raw bridge
    /// error). At the server's MaxSubscriptionsPerSession the hidden
    /// subscription gives up its slot (when it holds no UI watch) and the
    /// call is tried once more.
    private func createSubscriptionOnServer(_ spec: SubscriptionSpec,
                                            mayTakeHiddenSlot: Bool = true) async throws -> OPCSubscriptionResult {
        let channel = try channel()
        let interval = spec.publishingInterval, lifetime = spec.lifetimeCount
        let keepAlive = spec.maxKeepAliveCount, maxNotifications = spec.maxNotificationsPerPublish
        let priority = spec.priority, enabled = spec.publishingEnabled
        let create: @Sendable (OPCUAClient) throws -> OPCSubscriptionResult = { client in
            // A non-Sendable builder: built where it is used.
            let params = OPCSubscriptionParameters.default()
            params.publishingInterval = interval
            params.lifetimeCount = lifetime
            params.maxKeepAliveCount = keepAlive
            params.maxNotificationsPerPublish = maxNotifications
            params.priority = priority
            params.publishingEnabled = enabled
            return try client.createSubscription(params)
        }
        do {
            return try await channel.call(create)
        } catch where mayTakeHiddenSlot && OPCUAStatusCode(error: error)?.code == Self.badTooManySubscriptions {
            guard await yieldHiddenSubscriptionSlot() else { throw error }
            return try await channel.call(create)
        }
    }

    func deleteSubscription(_ subscriptionId: UInt32) async throws {
        let channel = try channel()
        let index = plan.firstIndex { $0.liveId == subscriptionId || ($0.liveId == nil && $0.publishedId == subscriptionId) }
        // Read before the await: the plan may change meanwhile.
        let deletedLocalId = index.map { plan[$0].localId }
        // Not live (lost, waiting to be re-created): nothing to delete on the server.
        if index.map({ plan[$0].liveId != nil }) ?? true {
            do {
                try await channel.call { try $0.deleteSubscription(subscriptionId) }
            } catch let error as CancellationError {
                throw error
            } catch {
                // A subscription the server dropped is gone anyway.
                let lost = subscriptions.first { $0.id == subscriptionId }?.lostReason != nil
                if !lost { throw OPCUAError.subscriptionFailed(OPCUAError.describe(error)) }
            }
        }
        if let localId = deletedLocalId, let current = planIndex(localId) {
            forgetHandles(of: plan[current])
            plan.remove(at: current)
            rememberedTargetRemoved(at: current)
        }
        removeLiveSubscription(subscriptionId)
        if defaultSubscriptionId == subscriptionId { adjustDefaultSubscription(nil) }
        planChanged()
        logEntry(.subscription, String(localized: "Subscription \(subscriptionId) deleted"))
    }

    /// Enable / disable publishing for an active subscription, via the real
    /// `UA_Client_Subscriptions_setPublishingMode` service in the C++ layer.
    func setPublishingMode(subscriptionId: UInt32, enabled: Bool) async throws {
        try await perform(OPCUAError.subscriptionFailed) {
            try $0.setPublishingMode(enabled, forSubscription: subscriptionId)
        }
        // Mirror the server-side state so the UI shows (and a restore re-creates)
        // the real publishing mode.
        if let index = plan.firstIndex(where: { $0.liveId == subscriptionId }) {
            plan[index].publishingEnabled = enabled
        }
        if let index = subscriptions.firstIndex(where: { $0.id == subscriptionId }) {
            subscriptions[index].isEnabled = enabled
        }
        planChanged(structure: false)
    }

    /// Changes publishing interval, lifetime, keep-alive, notifications per
    /// publish and priority of a live subscription (ModifySubscription).
    func modifySubscription(_ subscriptionId: UInt32, publishingInterval: Double, lifetimeCount: UInt32,
                            maxKeepAliveCount: UInt32, maxNotificationsPerPublish: UInt32,
                            priority: UInt8) async throws {
        let publishingInterval = Self.clamped(publishingInterval, to: Self.publishingIntervalRange,
                                              fallback: AppSettings.clampedPublishingInterval)
        let enabled = plan.first { $0.liveId == subscriptionId }?.publishingEnabled ?? true
        let revised = try await perform(OPCUAError.subscriptionFailed) { client in
            let params = OPCSubscriptionParameters.default()
            params.publishingInterval = publishingInterval
            params.lifetimeCount = lifetimeCount
            params.maxKeepAliveCount = maxKeepAliveCount
            params.maxNotificationsPerPublish = maxNotificationsPerPublish
            params.priority = priority
            params.publishingEnabled = enabled
            return try client.modifySubscription(subscriptionId, parameters: params)
        }
        if let index = plan.firstIndex(where: { $0.liveId == subscriptionId }) {
            plan[index].publishingInterval = publishingInterval
            plan[index].lifetimeCount = lifetimeCount
            plan[index].maxKeepAliveCount = maxKeepAliveCount
            plan[index].maxNotificationsPerPublish = maxNotificationsPerPublish
            plan[index].priority = priority
            plan[index].revisedPublishingInterval = revised.revisedPublishingInterval
            plan[index].revisedLifetimeCount = revised.revisedLifetimeCount
            plan[index].revisedMaxKeepAliveCount = revised.revisedMaxKeepAliveCount
        }
        if let index = subscriptions.firstIndex(where: { $0.id == subscriptionId }) {
            subscriptions[index].publishingInterval = publishingInterval
            subscriptions[index].lifetimeCount = lifetimeCount
            subscriptions[index].maxKeepAliveCount = maxKeepAliveCount
            subscriptions[index].maxNotificationsPerPublish = maxNotificationsPerPublish
            subscriptions[index].priority = priority
            subscriptions[index].revisedPublishingInterval = revised.revisedPublishingInterval
            subscriptions[index].revisedLifetimeCount = revised.revisedLifetimeCount
            subscriptions[index].revisedMaxKeepAliveCount = revised.revisedMaxKeepAliveCount
        }
        // The remembered target carries the interval.
        if defaultSubscriptionId == subscriptionId { rememberDefaultSubscription() }
        planChanged(structure: false)
        logEntry(.subscription, String(localized: "Subscription \(subscriptionId) modified"),
                 details: "publishingInterval=\(publishingInterval) (revised \(revised.revisedPublishingInterval))")
    }

    /// A live subscription for new items: `preferred` when it is live, else
    /// `defaultSubscriptionId`, else the first one; created when there is
    /// none. Waits for a running restore, and concurrent callers share one
    /// new subscription instead of creating one each.
    func ensureSubscription(preferred: UInt32? = nil) async throws -> UInt32 {
        if let restoreTask { await restoreTask.value }
        let live = subscriptions.filter { $0.lostReason == nil }
        for candidate in [preferred, defaultSubscriptionId] {
            if let candidate, live.contains(where: { $0.id == candidate }) { return candidate }
        }
        if let first = live.first { return first.id }
        if let pending = subscriptionCreation { return try await pending.value }
        let task = Task { try await self.createSubscription() }
        subscriptionCreation = task
        defer { subscriptionCreation = nil }
        return try await task.value
    }

    // Monitored Items

    /// Settings-backed default sampling interval (ms), clamped to >= 0.
    nonisolated static var settingsSamplingInterval: Double {
        max(AppSettings.defaultSamplingInterval, 0)
    }

    /// Requested publishing intervals stay within what the subscription
    /// dialog accepts, sampling intervals may also be -1 (the publishing
    /// interval). A hand-edited workspace file can carry any number.
    nonisolated static let publishingIntervalRange: ClosedRange<Double> = 0...3_600_000
    nonisolated static let samplingIntervalRange: ClosedRange<Double> = -1...3_600_000

    nonisolated static func clamped(_ value: Double, to range: ClosedRange<Double>, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// Whole milliseconds of an interval for a label; never traps on a
    /// non-finite or huge value.
    nonisolated static func wholeMilliseconds(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        return Int(min(max(value, -1e15), 1e15))
    }

    /// Settings-backed default queue size, clamped to 1...UInt32.max.
    nonisolated static var settingsQueueSize: UInt32 {
        UInt32(clamping: max(AppSettings.defaultQueueSize, 1))
    }

    /// Defaults for sampling interval and queue size come from Settings
    /// ("Monitored Item Defaults") when the caller passes no explicit values.
    func createMonitoredItem(
        nodeId: OPCUANodeId,
        displayName: String,
        subscriptionId: UInt32,
        samplingInterval: Double = OPCUAService.settingsSamplingInterval,
        queueSize: UInt32 = OPCUAService.settingsQueueSize,
        discardOldest: Bool = true,
        dataChangeFilter: OPCUADataChangeFilter? = nil,
        monitoringMode: OPCMonitoringMode = .reporting
    ) async throws -> OPCUAMonitoredItem {
        let request = MonitoredItemRequest(nodeId: nodeId, displayName: displayName, samplingInterval: samplingInterval,
                                           queueSize: queueSize, discardOldest: discardOldest,
                                           filter: dataChangeFilter ?? .default, mode: monitoringMode)
        guard let outcome = try await createMonitoredItems([request], subscriptionId: subscriptionId).first else {
            throw OPCUAError.monitoringFailed(String(localized: "The server returned an unexpected number of results."))
        }
        return try outcome.get()
    }

    /// Creates many monitored items with one CreateMonitoredItems request per
    /// chunk (the server's MaxMonitoredItemsPerCall). Results are index-aligned;
    /// a rejected item fails alone. Throws when the call as a whole failed.
    func createMonitoredItems(_ requests: [MonitoredItemRequest],
                              subscriptionId: UInt32) async throws -> [Result<OPCUAMonitoredItem, OPCUAError>] {
        let channel = try channel()
        guard !requests.isEmpty else { return [] }
        guard let subscriptionIndex = plan.firstIndex(where: { $0.liveId == subscriptionId }) else {
            throw OPCUAError.monitoringFailed(OPCUAStatusCode(code: 0x80280000).explained)
        }
        let subscriptionLocalId = plan[subscriptionIndex].localId
        var specs = requests.map {
            MonitoredItemSpec(nodeId: $0.nodeId, displayName: $0.displayName,
                              samplingInterval: Self.clamped($0.samplingInterval, to: Self.samplingIntervalRange,
                                                             fallback: Self.settingsSamplingInterval),
                              queueSize: $0.queueSize, discardOldest: $0.discardOldest, filter: $0.filter, mode: $0.mode)
        }
        let results: [OPCMonitoredItemResult]
        do {
            results = try await createOnServer(&specs, in: subscriptionId, channel: channel)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw OPCUAError.monitoringFailed(OPCUAError.describe(error))
        }

        var outcomes: [Result<OPCUAMonitoredItem, OPCUAError>] = []
        outcomes.reserveCapacity(specs.count)
        var orphans: [UInt32] = []
        let current = planIndex(subscriptionLocalId)
        for (spec, result) in zip(specs, results) {
            guard result.isGood() else {
                forgetHandle(spec.clientHandle)
                outcomes.append(.failure(.monitoringFailed(OPCUAStatusCode(code: result.status.code).explained)))
                continue
            }
            var live = spec
            live.liveKey = OPCUAMonitoredItem.Key(subscriptionId: subscriptionId, monitoredItemId: result.monitoredItemId)
            live.publishedKey = live.liveKey
            live.revisedSamplingInterval = result.revisedSamplingInterval
            live.revisedQueueSize = result.revisedQueueSize
            // Deleted while the request ran: remove the item again.
            guard let current, plan[current].liveId == subscriptionId else {
                forgetHandle(spec.clientHandle)
                orphans.append(result.monitoredItemId)
                outcomes.append(.failure(.monitoringFailed(OPCUAStatusCode(code: 0x80280000).explained)))
                continue
            }
            if let handle = live.clientHandle, let key = live.liveKey { clientHandleToKey[handle] = key }
            plan[current].items.append(live)
            let item = Self.liveItem(live, previous: nil)
            if let index = subscriptions.firstIndex(where: { $0.id == subscriptionId }) {
                subscriptions[index].monitoredItems.append(item)
            }
            outcomes.append(.success(item))
        }
        deleteOrphans(orphans, in: subscriptionId)
        planChanged()
        let added = outcomes.compactMap { try? $0.get() }
        if added.count == 1, let item = added.first {
            logEntry(.subscription, String(localized: "Monitoring \(item.displayName)"), details: item.nodeId.toString())
        } else if added.count > 1 {
            logEntry(.subscription, String(localized: "Monitoring \(added.count) items"),
                     details: added.prefix(20).map(\.displayName).joined(separator: ", "))
        }
        return outcomes
    }

    /// CreateMonitoredItems for `specs` (handles and names registered first,
    /// so the first notifications already carry them). Raw bridge errors.
    private func createOnServer(_ specs: inout [MonitoredItemSpec], in subscriptionId: UInt32,
                                channel: Channel) async throws -> [OPCMonitoredItemResult] {
        var parameters: [ItemParameters] = []
        parameters.reserveCapacity(specs.count)
        for index in specs.indices {
            let handle = nextClientHandle
            nextClientHandle &+= 1
            if nextClientHandle == 0 { nextClientHandle = 1 }
            specs[index].clientHandle = handle
            monitoredItemNodeNames[handle] = specs[index].displayName
            parameters.append(ItemParameters(spec: specs[index], clientHandle: handle))
        }
        let nodes = specs.map { $0.nodeId.toObjC() }
        let itemParameters = parameters
        let maxPerCall = serverCapabilities.operationLimits.maxMonitoredItemsPerCall
        do {
            let results = try await channel.call { client in
                try client.createMonitoredItems(forNodes: nodes, inSubscription: subscriptionId,
                                                withParameters: itemParameters.map { $0.objc() }, maxPerCall: maxPerCall)
            }
            guard results.count == specs.count else {
                throw OPCUAError.monitoringFailed(String(localized: "The server returned an unexpected number of results."))
            }
            return results
        } catch {
            for spec in specs { forgetHandle(spec.clientHandle) }
            throw error
        }
    }

    /// Sendable monitoring parameters; the ObjC builder is made on the queue.
    private struct ItemParameters: Sendable {
        let samplingInterval: Double
        let queueSize: UInt32
        let discardOldest: Bool
        let filter: OPCUADataChangeFilter?
        let mode: OPCMonitoringMode
        let clientHandle: UInt32

        init(spec: MonitoredItemSpec, clientHandle: UInt32) {
            samplingInterval = spec.samplingInterval
            queueSize = spec.queueSize
            discardOldest = spec.discardOldest
            // Only a filter that filters is sent.
            filter = spec.filter.trigger != .statusValue || spec.filter.deadbandType != .none ? spec.filter : nil
            mode = spec.mode
            self.clientHandle = clientHandle
        }

        nonisolated func objc() -> OPCMonitoringParameters {
            let params = OPCUAService.monitoringParameters(samplingInterval: samplingInterval, queueSize: queueSize,
                                                           discardOldest: discardOldest, filter: filter)
            params.clientHandle = clientHandle
            params.monitoringMode = mode
            return params
        }
    }

    func deleteMonitoredItem(_ monitoredItemId: UInt32, from subscriptionId: UInt32) async throws {
        try await deleteMonitoredItems([OPCUAMonitoredItem.Key(subscriptionId: subscriptionId,
                                                               monitoredItemId: monitoredItemId)])
    }

    /// Deletes data and event items with one request per subscription. Items
    /// the server no longer knows count as deleted.
    func deleteMonitoredItems(_ keys: [OPCUAMonitoredItem.Key]) async throws {
        let channel = try channel()
        var firstError: (any Error)?
        for (subscriptionId, group) in Dictionary(grouping: keys, by: \.subscriptionId) {
            let planned = plannedKeys()
            let liveIds = group.filter { planned.live.contains($0) || !planned.all.contains($0) }.map(\.monitoredItemId)
            if !liveIds.isEmpty {
                do {
                    let ids = liveIds.map { NSNumber(value: $0) }
                    let statuses = try await channel.call {
                        try $0.deleteMonitoredItems(ids, fromSubscription: subscriptionId, maxPerCall: 0)
                    }
                    for (id, status) in zip(liveIds, statuses) where status.code != 0 && status.code & 0xFFFF_0000 != 0x80420000 {
                        firstError = firstError ?? OPCUAError.monitoringFailed(
                            "\(id): \(OPCUAStatusCode(code: status.code).explained)")
                    }
                } catch let error as CancellationError {
                    throw error
                } catch {
                    // The subscription itself is gone: its items are too.
                    if OPCUAStatusCode(error: error)?.code != 0x80280000 {
                        firstError = firstError ?? error
                        continue
                    }
                }
            }
            removeFromPlan(Set(group))
        }
        planChanged()
        if let firstError { throw OPCUAError.monitoringFailed(OPCUAError.describe(firstError)) }
    }

    /// Set monitoring mode for a monitored item (Disabled / Sampling / Reporting).
    func setMonitoringMode(
        subscriptionId: UInt32,
        monitoredItemId: UInt32,
        mode: OPCMonitoringMode
    ) async throws {
        try await perform(OPCUAError.monitoringFailed) {
            try $0.setMonitoringMode(mode, forMonitoredItem: monitoredItemId, inSubscription: subscriptionId)
        }
        let key = OPCUAMonitoredItem.Key(subscriptionId: subscriptionId, monitoredItemId: monitoredItemId)
        updateItem(key) { spec, item in
            spec.mode = mode
            item?.monitoringMode = mode
        }
    }

    /// Live-modify a MonitoredItem (sampling interval, queue size, deadband)
    /// without recreating it. Routes through UA_Client_MonitoredItems_modify.
    func modifyMonitoredItem(
        subscriptionId: UInt32,
        monitoredItemId: UInt32,
        samplingInterval: Double,
        queueSize: UInt32,
        discardOldest: Bool = true,
        dataChangeFilter: OPCUADataChangeFilter? = nil
    ) async throws {
        let samplingInterval = Self.clamped(samplingInterval, to: Self.samplingIntervalRange,
                                            fallback: Self.settingsSamplingInterval)
        let result = try await perform(OPCUAError.monitoringFailed) { client in
            // The parameters are a non-Sendable builder: build them in the call.
            let params = Self.monitoringParameters(samplingInterval: samplingInterval, queueSize: queueSize,
                                                   discardOldest: discardOldest, filter: dataChangeFilter)
            return try client.modifyMonitoredItem(monitoredItemId, inSubscription: subscriptionId, with: params)
        }
        // Mirrored so the row shows it and a restore re-creates it this way.
        // The revised values replace the ones of the creation, else the next
        // commit of the plan would show those again.
        let key = OPCUAMonitoredItem.Key(subscriptionId: subscriptionId, monitoredItemId: monitoredItemId)
        updateItem(key) { spec, item in
            spec.samplingInterval = samplingInterval
            spec.queueSize = queueSize
            spec.discardOldest = discardOldest
            spec.filter = dataChangeFilter ?? .default
            spec.revisedSamplingInterval = result.revisedSamplingInterval
            spec.revisedQueueSize = result.revisedQueueSize
            item?.samplingInterval = result.revisedSamplingInterval
            item?.queueSize = result.revisedQueueSize
            item?.discardOldest = discardOldest
            item?.dataChangeFilter = dataChangeFilter ?? .default
        }
    }

    /// OPCMonitoringParameters from Sendable values (call where it is used).
    private nonisolated static func monitoringParameters(samplingInterval: Double, queueSize: UInt32,
                                                         discardOldest: Bool,
                                                         filter: OPCUADataChangeFilter?) -> OPCMonitoringParameters {
        let params = OPCMonitoringParameters.default()
        params.samplingInterval = samplingInterval
        params.queueSize = queueSize
        params.discardOldest = discardOldest
        if let filter {
            let objFilter = OPCDataChangeFilter()
            objFilter.trigger = OPCDataChangeTrigger(rawValue: filter.trigger.rawValue) ?? .statusValue
            objFilter.deadbandType = OPCDeadbandType(rawValue: filter.deadbandType.rawValue) ?? .none
            objFilter.deadbandValue = filter.deadbandValue
            params.filter = objFilter
        }
        return params
    }

    // Event Monitoring

    /// Creates an event monitor and keeps it in the plan, so it is
    /// re-created with every subscription restore.
    func startEventMonitor(_ request: EventMonitorRequest, in subscriptionId: UInt32) async throws -> EventMonitorStatus {
        let channel = try channel()
        guard let subscriptionIndex = plan.firstIndex(where: { $0.liveId == subscriptionId }) else {
            throw OPCUAError.monitoringFailed(OPCUAStatusCode(code: 0x80280000).explained)
        }
        let subscriptionLocalId = plan[subscriptionIndex].localId
        var spec = EventMonitorSpec(nodeId: request.nodeId, samplingInterval: request.samplingInterval,
                                    queueSize: request.queueSize, ofType: request.ofType,
                                    selectFields: request.selectFields, whereField: request.whereField,
                                    whereOp: request.whereOp, whereValue: request.whereValue)
        let result: OPCMonitoredItemResult
        do {
            result = try await createEventMonitorOnServer(spec, in: subscriptionId, channel: channel)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw OPCUAError.monitoringFailed(OPCUAError.describe(error))
        }
        guard result.isGood() else {
            throw OPCUAError.monitoringFailed(Self.describeEventFailure(result))
        }
        let key = OPCUAMonitoredItem.Key(subscriptionId: subscriptionId, monitoredItemId: result.monitoredItemId)
        guard let current = planIndex(subscriptionLocalId), plan[current].liveId == subscriptionId else {
            deleteOrphans([result.monitoredItemId], in: subscriptionId)
            throw OPCUAError.monitoringFailed(OPCUAStatusCode(code: 0x80280000).explained)
        }
        spec.liveKey = key
        spec.publishedKey = key
        spec.revisedQueueSize = result.revisedQueueSize
        plan[current].eventMonitors.append(spec)
        planChanged()
        return EventMonitorStatus(localId: spec.localId, key: key, revisedQueueSize: result.revisedQueueSize, lastError: nil)
    }

    /// Where an event monitor of the plan lives now; nil when it is no
    /// longer planned (deleted, or the connection was closed).
    func eventMonitorStatus(_ localId: UUID) -> EventMonitorStatus? {
        // During a manual reconnect the plan waits in `preservedPlan`.
        for subscription in plan + (preservedPlan?.plan ?? []) {
            if let spec = subscription.eventMonitors.first(where: { $0.localId == localId }) {
                return EventMonitorStatus(localId: localId, key: spec.liveKey,
                                          revisedQueueSize: spec.revisedQueueSize, lastError: spec.lastError)
            }
        }
        return nil
    }

    /// Deletes an event monitor (on the server when it is live) and drops it
    /// from the plan.
    func stopEventMonitor(_ localId: UUID) async throws {
        guard let status = eventMonitorStatus(localId) else { return }
        if let key = status.key {
            try await deleteMonitoredItems([key])
        } else {
            for index in plan.indices { plan[index].eventMonitors.removeAll { $0.localId == localId } }
            planChanged()
        }
    }

    /// Creates an event monitor in the plan; returns its MonitoredItemId.
    func createEventMonitor(
        nodeId: OPCUANodeId,
        subscriptionId: UInt32,
        samplingInterval: Double = 0,
        ofType eventTypeFilter: OPCUANodeId? = nil,
        selectFields: [String]? = nil,
        whereField: String? = nil,
        whereOp: Int32 = -1,
        whereValue: String? = nil
    ) async throws -> UInt32 {
        let request = EventMonitorRequest(nodeId: nodeId, ofType: eventTypeFilter, selectFields: selectFields,
                                          whereField: whereField, whereOp: whereOp, whereValue: whereValue,
                                          samplingInterval: samplingInterval)
        let status = try await startEventMonitor(request, in: subscriptionId)
        return status.key?.monitoredItemId ?? 0
    }

    private func createEventMonitorOnServer(_ spec: EventMonitorSpec, in subscriptionId: UInt32,
                                            channel: Channel) async throws -> OPCMonitoredItemResult {
        let objcId = spec.nodeId.toObjC()
        let objcType = spec.ofType?.toObjC()
        let samplingInterval = spec.samplingInterval, queueSize = spec.queueSize
        let selectFields = spec.selectFields, whereField = spec.whereField
        let whereOp = spec.whereOp, whereValue = spec.whereValue
        let handle = nextClientHandle
        nextClientHandle &+= 1
        if nextClientHandle == 0 { nextClientHandle = 1 }
        return try await channel.call { client in
            let params = OPCMonitoringParameters.default()
            params.samplingInterval = samplingInterval
            params.queueSize = queueSize
            params.discardOldest = true
            params.clientHandle = handle
            return try client.createEventMonitor(forNode: objcId, inSubscription: subscriptionId, with: params,
                                                 ofTypeEventTypeId: objcType, selectFields: selectFields,
                                                 whereField: whereField, whereOp: whereOp, whereValue: whereValue)
        }
    }

    /// Status plus the select/where clauses the server rejected.
    private static func describeEventFailure(_ result: OPCMonitoredItemResult) -> String {
        var text = OPCUAStatusCode(code: result.status.code).explained
        let issues = result.filterIssues.map { "\($0.operand): \(OPCUAStatusCode(code: $0.status.code).name)" }
        if !issues.isEmpty { text += "\n" + issues.joined(separator: "\n") }
        return text
    }

    // Namespace Operations

    func getNamespaceIndex(for uri: String) async throws -> UInt16 {
        try await perform(OPCUAError.operationFailed) { try $0.namespaceIndex(forUri: uri).uint16Value }
    }

    func getNamespaceUri(for index: UInt16) async throws -> String {
        try await perform(OPCUAError.operationFailed) { try $0.getNamespaceUri(for: index) }
    }

    /// A NodeId from text, including `nsu=<uri>;…` (resolved against this
    /// server's namespace table).
    func parseNodeId(_ text: String) -> OPCUANodeId? {
        OPCUANodeId.parse(text, namespaces: namespaceArray)
    }

    // Plan bookkeeping

    private func planIndex(_ localId: UUID) -> Int? {
        plan.firstIndex { $0.localId == localId }
    }

    /// Live keys and every key (live or shown) of the plan, built once so a
    /// bulk operation on thousands of items stays linear.
    private func plannedKeys() -> (live: Set<OPCUAMonitoredItem.Key>, all: Set<OPCUAMonitoredItem.Key>) {
        var live: Set<OPCUAMonitoredItem.Key> = []
        var all: Set<OPCUAMonitoredItem.Key> = []
        for sub in plan {
            for item in sub.items {
                if let key = item.liveKey { live.insert(key); all.insert(key) }
                if let key = item.publishedKey { all.insert(key) }
            }
            for monitor in sub.eventMonitors {
                if let key = monitor.liveKey { live.insert(key); all.insert(key) }
                if let key = monitor.publishedKey { all.insert(key) }
            }
        }
        return (live, all)
    }

    /// Drops the items (data or event) with these live or shown keys, with
    /// one pass over the plan and one publish of `subscriptions`.
    private func removeFromPlan(_ keys: Set<OPCUAMonitoredItem.Key>) {
        guard !keys.isEmpty else { return }
        func matches(_ live: OPCUAMonitoredItem.Key?, _ shown: OPCUAMonitoredItem.Key?) -> Bool {
            (live.map { keys.contains($0) } ?? false) || (shown.map { keys.contains($0) } ?? false)
        }
        for index in plan.indices {
            var kept: [MonitoredItemSpec] = []
            kept.reserveCapacity(plan[index].items.count)
            for item in plan[index].items {
                if matches(item.liveKey, item.publishedKey) {
                    forgetHandle(item.clientHandle)
                } else {
                    kept.append(item)
                }
            }
            if kept.count != plan[index].items.count { plan[index].items = kept }
            plan[index].eventMonitors.removeAll { matches($0.liveKey, $0.publishedKey) }
        }
        var updated = subscriptions
        var changed = false
        for (subscriptionId, group) in Dictionary(grouping: keys, by: \.subscriptionId) {
            guard let sub = updated.firstIndex(where: { $0.id == subscriptionId }) else { continue }
            let ids = Set(group.map(\.monitoredItemId))
            updated[sub].monitoredItems.removeAll { ids.contains($0.monitoredItemId) }
            changed = true
        }
        if changed {
            subscriptions = updated
            positionIndex = nil
        }
    }

    /// Applies a change to the planned item and its live row.
    private func updateItem(_ key: OPCUAMonitoredItem.Key,
                            _ change: (inout MonitoredItemSpec, inout OPCUAMonitoredItem?) -> Void) {
        guard let sub = plan.firstIndex(where: { $0.items.contains { $0.liveKey == key } }),
              let index = plan[sub].items.firstIndex(where: { $0.liveKey == key }) else { return }
        var spec = plan[sub].items[index]
        var item: OPCUAMonitoredItem?
        let liveSub = subscriptions.firstIndex { $0.id == key.subscriptionId }
        let liveItem = liveSub.flatMap { s in subscriptions[s].monitoredItems.firstIndex { $0.id == key } }
        if let liveSub, let liveItem { item = subscriptions[liveSub].monitoredItems[liveItem] }
        change(&spec, &item)
        plan[sub].items[index] = spec
        if let liveSub, let liveItem, let item { subscriptions[liveSub].monitoredItems[liveItem] = item }
        planChanged(structure: false)
    }

    private func removeLiveSubscription(_ id: UInt32) {
        subscriptions.removeAll { $0.id == id }
        positionIndex = nil
    }

    private func forgetHandle(_ handle: UInt32?) {
        guard let handle else { return }
        monitoredItemNodeNames.removeValue(forKey: handle)
        clientHandleToKey.removeValue(forKey: handle)
        uncommittedValues.removeValue(forKey: handle)
    }

    private func forgetHandles(of spec: SubscriptionSpec) {
        for item in spec.items { forgetHandle(item.clientHandle) }
    }

    /// Items created for something deleted meanwhile: removed best-effort.
    private func deleteOrphans(_ ids: [UInt32], in subscriptionId: UInt32) {
        guard !ids.isEmpty, let channel = try? channel() else { return }
        let numbers = ids.map { NSNumber(value: $0) }
        Task {
            _ = try? await channel.call { try $0.deleteMonitoredItems(numbers, fromSubscription: subscriptionId, maxPerCall: 0) }
        }
    }

    /// After every plan mutation: the pending list and revision for observers.
    private func planChanged(structure: Bool = true) {
        if structure { positionIndex = nil }
        updatePendingRestore()
        planRevision &+= 1
    }

    private func updatePendingRestore() {
        var pending: [PendingRestoreItem] = []
        for sub in plan {
            if sub.liveId == nil {
                pending.append(PendingRestoreItem(
                    id: sub.localId, kind: .subscription,
                    displayName: String(localized: "Subscription (\(Self.wholeMilliseconds(sub.publishingInterval)) ms)"),
                    nodeId: nil, lastError: sub.lastError ?? sub.lostReason, attempts: sub.failedAttempts,
                    isGivenUp: sub.failedAttempts >= Self.maxAutomaticAttempts))
            }
            for item in sub.items where item.liveKey == nil {
                pending.append(PendingRestoreItem(
                    id: item.localId, kind: .monitoredItem, displayName: item.displayName, nodeId: item.nodeId,
                    lastError: item.lastError, attempts: item.failedAttempts,
                    isGivenUp: item.failedAttempts >= Self.maxAutomaticAttempts))
            }
            for monitor in sub.eventMonitors where monitor.liveKey == nil {
                pending.append(PendingRestoreItem(
                    id: monitor.localId, kind: .eventMonitor, displayName: String(localized: "Event monitor"),
                    nodeId: monitor.nodeId, lastError: monitor.lastError, attempts: monitor.failedAttempts,
                    isGivenUp: monitor.failedAttempts >= Self.maxAutomaticAttempts))
            }
        }
        if pending != pendingRestore { pendingRestore = pending }
    }

    /// Drops a waiting item, event monitor or subscription from the plan.
    func discardPendingRestore(_ id: UUID) {
        plan.removeAll { $0.localId == id && $0.liveId == nil }
        for index in plan.indices {
            plan[index].items.removeAll { $0.localId == id && $0.liveKey == nil }
            plan[index].eventMonitors.removeAll { $0.localId == id && $0.liveKey == nil }
        }
        planChanged()
    }

    /// Tries everything waiting again now, including given-up items.
    func retryPendingRestore() {
        for index in plan.indices {
            plan[index].failedAttempts = 0
            for item in plan[index].items.indices { plan[index].items[item].failedAttempts = 0 }
            for monitor in plan[index].eventMonitors.indices { plan[index].eventMonitors[monitor].failedAttempts = 0 }
        }
        retryBackoffIndex = 0
        planChanged(structure: false)
        requestPendingRestore()
    }

    /// The live row of a subscription spec (not-yet-live items are left out).
    private static func liveSubscription(_ spec: SubscriptionSpec,
                                         previous: [OPCUAMonitoredItem.Key: OPCUAMonitoredItem],
                                         uncommitted: [UInt32: UncommittedValue] = [:]) -> OPCUASubscription {
        var subscription = OPCUASubscription(
            id: spec.liveId ?? spec.publishedId ?? 0, publishingInterval: spec.publishingInterval,
            lifetimeCount: spec.lifetimeCount, maxKeepAliveCount: spec.maxKeepAliveCount,
            maxNotificationsPerPublish: spec.maxNotificationsPerPublish, priority: spec.priority,
            isEnabled: spec.publishingEnabled)
        subscription.revisedPublishingInterval = spec.revisedPublishingInterval
        subscription.revisedLifetimeCount = spec.revisedLifetimeCount
        subscription.revisedMaxKeepAliveCount = spec.revisedMaxKeepAliveCount
        subscription.lostReason = spec.lostReason
        // A lost subscription keeps showing its items under the old ids.
        let showsOldIds = spec.liveId == nil
        subscription.monitoredItems = spec.items.compactMap { item in
            guard item.liveKey != nil || (showsOldIds && item.publishedKey != nil) else { return nil }
            return liveItem(item, previous: item.publishedKey.flatMap { previous[$0] },
                            uncommitted: item.clientHandle.flatMap { uncommitted[$0] })
        }
        return subscription
    }

    private static func liveItem(_ spec: MonitoredItemSpec, previous: OPCUAMonitoredItem?,
                                 uncommitted: UncommittedValue? = nil) -> OPCUAMonitoredItem {
        let key = spec.liveKey ?? spec.publishedKey ?? OPCUAMonitoredItem.Key(subscriptionId: 0, monitoredItemId: 0)
        var item = OPCUAMonitoredItem(
            id: key.monitoredItemId, subscriptionId: key.subscriptionId, nodeId: spec.nodeId,
            displayName: spec.displayName,
            samplingInterval: spec.revisedSamplingInterval ?? spec.samplingInterval,
            queueSize: spec.revisedQueueSize ?? spec.queueSize, discardOldest: spec.discardOldest,
            monitoringMode: spec.mode, dataChangeFilter: spec.filter)
        // A value the re-created item delivered before the commit wins;
        // otherwise the last value carries over.
        if let uncommitted, let value = uncommitted.value {
            item.lastValue = value
            item.lastUpdateTime = uncommitted.time
        } else {
            item.lastValue = previous?.lastValue
            item.lastUpdateTime = previous?.lastUpdateTime
        }
        return item
    }

    // Callbacks

    /// Clears every callback before a teardown so a late notification can't
    /// mutate the state that is about to be reset or resurrect a discarded
    /// session. The bridge drops blocks queued for a detached callback.
    private static func detachCallbacks(from client: OPCUAClient) {
        client.connectionStateCallback = nil
        client.sessionEventCallback = nil
        client.subscriptionStatusCallback = nil
        client.dataChangeCallback = nil
        client.eventCallback = nil
        client.errorCallback = nil
    }

    // The bridge calls every callback on the main queue (NS_SWIFT_UI_ACTOR),
    // one hop per C++ delivery, so the bodies update state directly.
    private func setupCallbacks(for client: OPCUAClient) {
        client.sessionEventCallback = { [weak self] event in
            // Ignore notifications that arrive after a user-initiated
            // disconnect so we don't resurrect a "Reconnecting…" state for a
            // socket we closed on purpose.
            guard let self, !self.userInitiatedDisconnect else { return }
            self.handleSessionEvent(event)
        }

        client.subscriptionStatusCallback = { [weak self] event in
            guard let self, !self.userInitiatedDisconnect else { return }
            self.handleSubscriptionStatus(event)
        }

        client.dataChangeCallback = { [weak self] _, notifications in
            // No late append or persistence after a deliberate disconnect.
            guard let self, !self.userInitiatedDisconnect else { return }
            self.ingestDataChanges(notifications)
        }

        client.eventCallback = { [weak self] _, events in
            // No late append or persistence after a deliberate disconnect.
            guard let self, !self.userInitiatedDisconnect else { return }

            // Model change monitors of the hidden subscription only bump
            // the address space generation.
            var newEvents: [OPCUAEvent] = []
            newEvents.reserveCapacity(events.count)
            var modelChanged = false
            for event in events {
                if self.modelChangeHandles.contains(event.clientHandle) {
                    modelChanged = true
                } else {
                    newEvents.append(OPCUAEvent(from: event))
                }
            }
            if modelChanged { self.noteAddressSpaceChanged() }
            guard !newEvents.isEmpty else { return }
            self.latestEvents = newEvents
            // Newest first (last notification at index 0), then trim to the
            // configured cap — a lowered setting shrinks the log at once.
            self.recentEvents.insert(contentsOf: newEvents.reversed(), at: 0)
            let cap = self.maxRecentItems
            if self.recentEvents.count > cap {
                self.recentEvents.removeLast(self.recentEvents.count - cap)
            }
            if self.persistToDatabase, let session = self.recordingSessionId {
                let registry = self.typeRegistry
                let database = self.database
                Task {
                    await database.saveEvents(newEvents, session: session,
                                                            describe: { registry.persistDescription($0) })
                }
            }
        }

        client.errorCallback = { [weak self] _, message in
            // No late error after a deliberate disconnect.
            guard let self, !self.userInitiatedDisconnect else { return }
            self.lastError = message
            self.logEntry(.error, message)
        }
    }

    /// One publish batch: one pass over the notifications, one publish of
    /// `subscriptions`, the logs and the history buffer. Items are found by
    /// client handle through an index kept between batches.
    private func ingestDataChanges(_ notifications: [OPCDataChangeNotification]) {
        guard !notifications.isEmpty else { return }
        let index = currentPositionIndex()
        var updated: [OPCUASubscription]?
        var newChanges: [OPCUADataChange] = []
        newChanges.reserveCapacity(notifications.count)
        var watched: [UUID: [OPCUANodeId: [OPCUADataValue]]] = [:]
        for notification in notifications {
            // Values of service-owned watches go to their watch only.
            if let watch = watchHandles[notification.clientHandle] {
                if let node = watches[watch]?.handles[notification.clientHandle] {
                    watched[watch, default: [:]][node, default: []].append(OPCUADataValue(from: notification.value))
                }
                continue
            }
            // Unknown handle: an item of a session or subscription this
            // service no longer tracks; it must not reach logs or history.
            guard let displayName = monitoredItemNodeNames[notification.clientHandle] else { continue }
            let key = clientHandleToKey[notification.clientHandle]
            let dataChange = OPCUADataChange(from: notification, displayName: displayName, itemKey: key)
            newChanges.append(dataChange)
            if uncommittedValues[notification.clientHandle] != nil {
                uncommittedValues[notification.clientHandle] = UncommittedValue(value: dataChange.value,
                                                                                time: dataChange.timestamp)
            }
            guard let key, let position = index[key] else { continue }
            if updated == nil { updated = subscriptions }
            updated?[position.subscription].monitoredItems[position.item].lastValue = dataChange.value
            updated?[position.subscription].monitoredItems[position.item].lastUpdateTime = dataChange.timestamp
        }
        for (watch, values) in watched { watches[watch]?.deliver(values) }
        guard !newChanges.isEmpty else { return }
        if let updated {
            // Values only: the structure (and so the index) is unchanged.
            subscriptions = updated
            positionIndex = index
        }

        // Per-item time series consume the delta in chronological
        // order (oldest→newest), each sample exactly once.
        latestDataChanges = newChanges
        // Newest first: reverse the batch so the last notification ends up at index 0.
        recentDataChanges.insert(contentsOf: newChanges.reversed(), at: 0)
        let cap = maxRecentItems
        if recentDataChanges.count > cap {
            recentDataChanges.removeLast(recentDataChanges.count - cap)
        }
        enqueuePersist(newChanges.filter { shouldPersist($0) })
    }

    private func currentPositionIndex() -> [OPCUAMonitoredItem.Key: (subscription: Int, item: Int)] {
        if let positionIndex { return positionIndex }
        var index: [OPCUAMonitoredItem.Key: (subscription: Int, item: Int)] = [:]
        for (s, subscription) in subscriptions.enumerated() where subscription.lostReason == nil {
            for (i, item) in subscription.monitoredItems.enumerated() {
                index[item.id] = (s, i)
            }
        }
        positionIndex = index
        return index
    }

    /// Localized text of a session event (the client's own text goes to
    /// the log details).
    private func sessionText(_ event: OPCSessionEvent) -> String {
        let status = OPCUAStatusCode(code: event.status.code)
        switch event.kind {
        case .connected:
            return String(localized: "Connected to \(currentEndpointUrl ?? "")")
        case .resumed:
            return String(localized: "Session resumed")
        case .newSession:
            return String(localized: "New session after the connection was lost")
        case .lost:
            return status.isBad ? String(localized: "Connection lost: \(status.explained)")
                                : String(localized: "Connection lost")
        case .reconnectFailed:
            return String(localized: "Reconnect attempt \(event.attempt) failed: \(status.explained)")
        case .reconnectStopped:
            return String(localized: "Reconnect stopped after attempt \(event.attempt): \(status.explained)")
        case .disconnected:
            return String(localized: "Disconnected")
        @unknown default:
            return event.message
        }
    }

    private func handleSessionEvent(_ event: OPCSessionEvent) {
        let message = sessionText(event)
        let details = event.message
        let status = OPCUAStatusCode(code: event.status.code)
        switch event.kind {
        case .connected, .resumed, .newSession:
            lastConnectivityMessage = message
            logEntry(.connection, message, details: details)
            connectionState = .connected
            resumeRecordingAfterOutage()
            isReconnecting = false
            isReconnectStopped = false
            reconnectAttempts = 0
            lastReconnectError = nil
            nextReconnectAt = nil
            disconnectedSince = nil
            if event.kind == .newSession {
                // The server dropped every subscription of the old session
                // (event.droppedSubscriptionIds): re-create the whole plan.
                for index in plan.indices {
                    forgetHandles(of: plan[index])
                    plan[index].forgetSession()
                    plan[index].lostReason = nil
                }
                clientHandleToKey = [:]
                uncommittedValues = [:]
                startRestore(newSession: true, oldNamespaces: namespaceArray)
                // The hidden subscription died with the old session too.
                restoreHiddenMonitoring()
            } else if event.kind == .resumed {
                // The session kept its subscriptions; the C++ layer probes each
                // one and reports a loss through the subscription status.
                requestPendingRestore()
                // The status watch reports changes only: read the state once.
                if monitorsServerStatus {
                    let generation = hiddenGeneration
                    Task { [weak self] in await self?.readServerStatus(generation: generation) }
                }
            }
        case .lost:
            // Dropped unexpectedly: show "Reconnecting…" until the session
            // re-activates or the client gives up (.reconnectStopped).
            cancelRestoreWork()
            lastConnectivityMessage = message
            logEntry(.connection, message, details: details)
            connectionState = .disconnected
            // No session, no state; an announced shutdown stays as the
            // likely reason until a session is back.
            serverState = nil
            isReconnecting = true
            isReconnectStopped = false
            reconnectAttempts = 1
            disconnectedSince = disconnectedSince ?? .now
            lastReconnectError = status.isBad ? status.explained : nil
            nextReconnectAt = nil
        case .reconnectFailed:
            // A routine failed attempt during an outage: no log line per try.
            lastConnectivityMessage = message
            reconnectAttempts = Int(event.attempt) + (event.willRetry ? 1 : 0)
            lastReconnectError = status.explained
            nextReconnectAt = event.willRetry ? Date.now.addingTimeInterval(Double(event.nextRetryMs) / 1000) : nil
        case .reconnectStopped:
            // Permanent error (credentials, certificate …): the client no
            // longer retries until `retryReconnectNow()`.
            lastConnectivityMessage = message
            logEntry(.connection, message, details: details)
            connectionState = .disconnected
            isReconnecting = false
            isReconnectStopped = true
            lastReconnectError = status.explained
            nextReconnectAt = nil
            endRecordingAfterOutage()
        case .disconnected:
            logEntry(.connection, message, details: details)
            connectionState = .disconnected
            isReconnecting = false
            nextReconnectAt = nil
        @unknown default:
            break
        }
    }

    /// A subscription the server dropped while the session lived on (lifetime
    /// expired during an outage, BadSubscriptionIdInvalid) delivers nothing
    /// more: flag it and re-create it with its items.
    private func handleSubscriptionStatus(_ event: OPCSubscriptionStatusEvent) {
        let subscriptionId = event.subscriptionId
        if subscriptionId == hiddenSubscriptionId {
            // The service's own subscription: re-created quietly.
            if event.lost { restoreHiddenMonitoring() }
            return
        }
        let status = OPCUAStatusCode(code: event.status.code)
        let reason = event.reason.isEmpty ? status.explained : "\(event.reason) (\(status.name))"
        guard event.lost else {
            logEntry(.subscription, String(localized: "Subscription \(subscriptionId): status change"), details: reason)
            return
        }
        markSubscriptionLost(subscriptionId, reason: reason)
    }

    /// The server no longer has this subscription: shown as lost, then
    /// re-created with its items and event monitors (also the test entry).
    func markSubscriptionLost(_ subscriptionId: UInt32, reason: String) {
        guard let index = plan.firstIndex(where: { $0.liveId == subscriptionId }) else { return }
        logEntry(.error, String(localized: "Subscription \(subscriptionId) lost"), details: reason)
        forgetHandles(of: plan[index])
        plan[index].forgetSession()
        plan[index].lostReason = reason
        // Shown as lost until the restore replaces it.
        if let live = subscriptions.firstIndex(where: { $0.id == subscriptionId }) {
            subscriptions[live].lostReason = reason
        }
        planChanged()
        requestPendingRestore()
    }

    // Restore

    /// A new session: everything is re-created (superseding a running pass,
    /// whose work belonged to the old session). Namespace table, server info,
    /// capabilities and data types are read again first.
    private func startRestore(newSession: Bool, oldNamespaces: [String]) {
        restoreTask?.cancel()
        retryTask?.cancel()
        retryTask = nil
        restoreRequested = false
        if newSession {
            sessionRefreshNamespaces = oldNamespaces
            sessionGenerationDue = true
            retryBackoffIndex = 0
            for index in plan.indices {
                plan[index].failedAttempts = 0
                for item in plan[index].items.indices { plan[index].items[item].failedAttempts = 0 }
                for monitor in plan[index].eventMonitors.indices { plan[index].eventMonitors[monitor].failedAttempts = 0 }
            }
        }
        restoreGeneration += 1
        let generation = restoreGeneration
        isRestoringSubscriptions = true
        restoreTask = Task { [weak self] in
            await self?.runRestore(generation: generation)
        }
    }

    /// Re-creates what is waiting (lost subscription, earlier failures). A
    /// running pass picks it up when it is done, so passes never overlap on
    /// one session.
    private func requestPendingRestore() {
        guard client != nil, connectionState.isConnected else { return }
        if restoreTask != nil {
            restoreRequested = true
            return
        }
        guard hasRestorableWork || sessionRefreshNamespaces != nil || sessionGenerationDue || needsCommit else { return }
        startRestore(newSession: false, oldNamespaces: [])
    }

    /// The plan has ids the UI was not shown yet (a pass was interrupted
    /// after creating them and the session resumed).
    private var needsCommit: Bool {
        plan.contains { sub in
            sub.lostReason == nil
                && (sub.liveId != sub.publishedId
                    || sub.items.contains { $0.liveKey != $0.publishedKey }
                    || sub.eventMonitors.contains { $0.liveKey != $0.publishedKey })
        }
    }

    private var hasRestorableWork: Bool {
        hasMissingNamespaces || plan.contains { sub in
            (sub.liveId == nil && sub.failedAttempts < Self.maxAutomaticAttempts)
                || (sub.liveId != nil && (sub.items.contains { $0.isRetryable(below: Self.maxAutomaticAttempts) }
                    || sub.eventMonitors.contains { $0.isRetryable(below: Self.maxAutomaticAttempts) }))
        }
    }

    /// Items or event monitors wait for a namespace URI the server does not
    /// list yet. Gateways often add namespaces a while after a restart, so
    /// every retry pass reads the NamespaceArray again.
    private var hasMissingNamespaces: Bool {
        plan.contains { sub in
            sub.items.contains { $0.missingNamespaceUri != nil }
                || sub.eventMonitors.contains { $0.missingNamespaceUri != nil }
        }
    }

    /// Stops restore and retry work (connection lost or closed); what is not
    /// live stays in the plan for the next session.
    private func cancelRestoreWork() {
        restoreTask?.cancel()
        restoreTask = nil
        retryTask?.cancel()
        retryTask = nil
        restoreRequested = false
        restoreGeneration += 1
        if preservedPlan == nil { isRestoringSubscriptions = false }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        generation == restoreGeneration && !Task.isCancelled && client != nil && connectionState.isConnected
    }

    private struct RestoreOutcome {
        var restoredItems = 0
        var failedItems = 0
        var restoredSubscriptions: [(old: UInt32?, new: UInt32, items: Int)] = []
        var eventMonitorSubscriptions: Set<UInt32> = []
        var movedNodes = 0
        var missingNamespaces: Set<String> = []
        var failures: [String] = []

        mutating func fail(_ text: String) {
            if failures.count < 10 { failures.append(text) }
        }
    }

    private func runRestore(generation: Int) async {
        defer {
            if generation == restoreGeneration {
                restoreTask = nil
                if preservedPlan == nil { isRestoringSubscriptions = false }
                // Asked for while the condition refresh ran: one more pass.
                if restoreRequested {
                    restoreRequested = false
                    requestPendingRestore()
                }
            }
        }
        var outcome = RestoreOutcome()
        while true {
            guard await restorePass(generation: generation, outcome: &outcome) else { return }
            guard restoreRequested, isCurrent(generation) else { break }
            restoreRequested = false
        }
        commitPlan()
        // Consumers see the swap while "restoring", then the generation.
        if preservedPlan == nil { isRestoringSubscriptions = false }
        let newSession = sessionGenerationDue
        if newSession {
            sessionGenerationDue = false
            sessionGeneration += 1
        }
        report(outcome, newSession: newSession)
        // Alarm states of re-created event monitors.
        for subscriptionId in outcome.eventMonitorSubscriptions {
            try? await conditionRefresh(subscriptionId: subscriptionId)
        }
        // A newer pass (new session) owns the retry timer and its backoff.
        guard isCurrent(generation) else { return }
        scheduleRetryIfNeeded(progress: outcome.restoredItems > 0 || !outcome.restoredSubscriptions.isEmpty)
    }

    /// One pass over the plan; false when the session went away (nothing is
    /// committed then, the next session starts over).
    private func restorePass(generation: Int, outcome: inout RestoreOutcome) async -> Bool {
        guard let channel = try? channel() else { return false }
        if let oldNamespaces = sessionRefreshNamespaces {
            let fresh = await loadNamespaceArray()
            guard isCurrent(generation) else { return false }
            // Types learned on the old session: everything goes when the
            // namespace table changed, otherwise only the outage's failures.
            typeRegistry.sessionRestored(oldNamespaces: oldNamespaces, newNamespaces: fresh)
            if let fresh {
                if let table = NamespaceRemap.table(old: oldNamespaces, new: fresh) {
                    applyNamespaceRemap(table, old: oldNamespaces, outcome: &outcome)
                }
                resolveMissingNamespaces(in: fresh)
            } else if !oldNamespaces.isEmpty {
                logEntry(.connection, String(localized: "The namespace table could not be read; node ids are used unchanged."))
            }
            await loadServerInfo()
            await loadServerCapabilities()
            guard isCurrent(generation) else { return false }
            sessionRefreshNamespaces = nil
        } else if hasMissingNamespaces {
            let fresh = await loadNamespaceArray()
            guard isCurrent(generation) else { return false }
            if let fresh { resolveMissingNamespaces(in: fresh) }
        }

        for localId in plan.map(\.localId) {
            guard isCurrent(generation) else { return false }
            guard var index = planIndex(localId) else { continue }
            if plan[index].liveId == nil {
                guard plan[index].failedAttempts < Self.maxAutomaticAttempts else { continue }
                let spec = plan[index]
                let created: OPCSubscriptionResult
                do {
                    created = try await createSubscriptionOnServer(spec)
                } catch {
                    guard isCurrent(generation) else { return false }
                    if Self.isConnectionLoss(error) { return false }
                    if let current = planIndex(localId) {
                        plan[current].lastError = OPCUAError.describe(error)
                        plan[current].failedAttempts += 1
                    }
                    outcome.failedItems += spec.items.count
                    outcome.fail(String(localized: "Subscription (\(Self.wholeMilliseconds(spec.publishingInterval)) ms): \(OPCUAError.describe(error))"))
                    continue
                }
                guard isCurrent(generation) else { return false }
                guard let current = planIndex(localId) else {
                    // Deleted while it was created.
                    _ = try? await channel.call { try $0.deleteSubscription(created.subscriptionId) }
                    continue
                }
                index = current
                plan[index].liveId = created.subscriptionId
                plan[index].revisedPublishingInterval = created.revisedPublishingInterval
                plan[index].revisedLifetimeCount = created.revisedLifetimeCount
                plan[index].revisedMaxKeepAliveCount = created.revisedMaxKeepAliveCount
                plan[index].lostReason = nil
                plan[index].lastError = nil
                plan[index].failedAttempts = 0
                outcome.restoredSubscriptions.append((spec.publishedId, created.subscriptionId, 0))
            }
            guard let subscriptionId = plan[index].liveId else { continue }

            // Data items: one bulk request for everything waiting.
            var waiting = plan[index].items.filter {
                $0.liveKey == nil && $0.failedAttempts < Self.maxAutomaticAttempts && $0.missingNamespaceUri == nil
            }
            if !waiting.isEmpty {
                let results: [OPCMonitoredItemResult]
                do {
                    results = try await createOnServer(&waiting, in: subscriptionId, channel: channel)
                } catch {
                    guard isCurrent(generation) else { return false }
                    if Self.isConnectionLoss(error) { return false }
                    markFailed(waiting.map(\.localId), in: localId, error: OPCUAError.describe(error), outcome: &outcome)
                    continue
                }
                guard isCurrent(generation) else {
                    for spec in waiting { forgetHandle(spec.clientHandle) }
                    return false
                }
                applyItemResults(waiting, results, subscriptionLocalId: localId, subscriptionId: subscriptionId,
                                 channel: channel, outcome: &outcome)
            }

            // Event monitors.
            for monitorId in (planIndex(localId).map { plan[$0].eventMonitors } ?? [])
                .filter({ $0.liveKey == nil && $0.failedAttempts < Self.maxAutomaticAttempts && $0.missingNamespaceUri == nil })
                .map(\.localId) {
                guard let s = planIndex(localId), let m = plan[s].eventMonitors.firstIndex(where: { $0.localId == monitorId }) else { continue }
                let spec = plan[s].eventMonitors[m]
                let result: OPCMonitoredItemResult
                do {
                    result = try await createEventMonitorOnServer(spec, in: subscriptionId, channel: channel)
                } catch {
                    guard isCurrent(generation) else { return false }
                    if Self.isConnectionLoss(error) { return false }
                    updateEventMonitor(monitorId, in: localId) {
                        $0.lastError = OPCUAError.describe(error)
                        $0.failedAttempts += 1
                    }
                    outcome.fail(String(localized: "Event monitor: \(OPCUAError.describe(error))"))
                    continue
                }
                guard isCurrent(generation) else { return false }
                guard result.isGood() else {
                    updateEventMonitor(monitorId, in: localId) {
                        $0.lastError = Self.describeEventFailure(result)
                        $0.failedAttempts += 1
                    }
                    outcome.fail(String(localized: "Event monitor: \(Self.describeEventFailure(result))"))
                    continue
                }
                let found = updateEventMonitor(monitorId, in: localId) {
                    $0.liveKey = OPCUAMonitoredItem.Key(subscriptionId: subscriptionId, monitoredItemId: result.monitoredItemId)
                    $0.revisedQueueSize = result.revisedQueueSize
                    $0.lastError = nil
                    $0.failedAttempts = 0
                }
                if found {
                    outcome.eventMonitorSubscriptions.insert(subscriptionId)
                } else {
                    deleteOrphans([result.monitoredItemId], in: subscriptionId)
                }
            }
        }
        return true
    }

    /// Stores the bulk results: live keys for created items, the error for
    /// rejected ones. Items deleted meanwhile are removed on the server again.
    private func applyItemResults(_ specs: [MonitoredItemSpec], _ results: [OPCMonitoredItemResult],
                                  subscriptionLocalId: UUID, subscriptionId: UInt32, channel: Channel,
                                  outcome: inout RestoreOutcome) {
        var orphans: [UInt32] = []
        var restored = 0
        // Positions looked up once: a restore of thousands of items stays linear.
        let s = planIndex(subscriptionLocalId).flatMap { plan[$0].liveId == subscriptionId ? $0 : nil }
        let position = s.map { s in
            Dictionary(plan[s].items.enumerated().map { ($1.localId, $0) }, uniquingKeysWith: { first, _ in first })
        } ?? [:]
        for (spec, result) in zip(specs, results) {
            guard let s, let i = position[spec.localId] else {
                forgetHandle(spec.clientHandle)
                if result.isGood() { orphans.append(result.monitoredItemId) }
                continue
            }
            if result.isGood() {
                let key = OPCUAMonitoredItem.Key(subscriptionId: subscriptionId, monitoredItemId: result.monitoredItemId)
                plan[s].items[i].liveKey = key
                plan[s].items[i].clientHandle = spec.clientHandle
                plan[s].items[i].revisedSamplingInterval = result.revisedSamplingInterval
                plan[s].items[i].revisedQueueSize = result.revisedQueueSize
                plan[s].items[i].lastError = nil
                plan[s].items[i].failedAttempts = 0
                if let handle = spec.clientHandle {
                    let shown = plan[s].items[i].publishedKey
                    if shown == key {
                        clientHandleToKey[handle] = key
                    } else {
                        // The rows show the previous ids until the commit (another
                        // item may be live under this new id there): values of the
                        // item go to its own row and trend through the id it is
                        // shown with, and wait for the commit.
                        clientHandleToKey[handle] = shown
                        uncommittedValues[handle] = UncommittedValue()
                    }
                }
                restored += 1
            } else {
                forgetHandle(spec.clientHandle)
                let text = OPCUAStatusCode(code: result.status.code).explained
                plan[s].items[i].lastError = text
                plan[s].items[i].failedAttempts += 1
                outcome.failedItems += 1
                outcome.fail("\(spec.displayName): \(text)")
            }
        }
        outcome.restoredItems += restored
        if let last = outcome.restoredSubscriptions.indices.last, outcome.restoredSubscriptions[last].new == subscriptionId {
            outcome.restoredSubscriptions[last].items += restored
        }
        deleteOrphans(orphans, in: subscriptionId)
    }

    private func markFailed(_ itemIds: [UUID], in subscriptionLocalId: UUID, error: String,
                            outcome: inout RestoreOutcome) {
        guard let s = planIndex(subscriptionLocalId) else { return }
        let itemIds = Set(itemIds)
        for i in plan[s].items.indices where itemIds.contains(plan[s].items[i].localId) {
            plan[s].items[i].lastError = error
            plan[s].items[i].failedAttempts += 1
            outcome.failedItems += 1
        }
        outcome.fail(error)
    }

    @discardableResult
    private func updateEventMonitor(_ id: UUID, in subscriptionLocalId: UUID,
                                    _ change: (inout EventMonitorSpec) -> Void) -> Bool {
        guard let s = planIndex(subscriptionLocalId),
              let m = plan[s].eventMonitors.firstIndex(where: { $0.localId == id }) else { return false }
        change(&plan[s].eventMonitors[m])
        return true
    }

    /// Moves node ids (items, event type filters and fields, marked nodes) to
    /// the namespace indices of the new table. Ids whose namespace is gone are
    /// not created on another node: they wait with an error instead.
    private func applyNamespaceRemap(_ table: [UInt16: UInt16?], old: [String], outcome: inout RestoreOutcome) {
        func uri(_ index: UInt16) -> String {
            Int(index) < old.count ? old[Int(index)] : "ns=\(index)"
        }
        let missingError = { (index: UInt16) in
            String(localized: "The namespace \(uri(index)) no longer exists on the server.")
        }
        for s in plan.indices {
            for i in plan[s].items.indices where plan[s].items[i].missingNamespaceUri == nil {
                let nodeId = plan[s].items[i].nodeId
                guard table[nodeId.namespaceIndex] != nil else { continue }
                if let moved = NamespaceRemap.remap(nodeId, with: table) {
                    plan[s].items[i].nodeId = moved
                    outcome.movedNodes += 1
                } else {
                    plan[s].items[i].lastError = missingError(nodeId.namespaceIndex)
                    plan[s].items[i].missingNamespaceUri = uri(nodeId.namespaceIndex)
                    outcome.missingNamespaces.insert(uri(nodeId.namespaceIndex))
                }
            }
            for m in plan[s].eventMonitors.indices where plan[s].eventMonitors[m].missingNamespaceUri == nil {
                var monitor = plan[s].eventMonitors[m]
                var gone: UInt16?
                if let type = monitor.ofType, table[type.namespaceIndex] != nil {
                    if let moved = NamespaceRemap.remap(type, with: table) { monitor.ofType = moved } else { gone = type.namespaceIndex }
                }
                if let fields = monitor.selectFields {
                    let mapped = fields.compactMap { NamespaceRemap.remapFieldKey($0, with: table) }
                    // A field of a vanished namespace is dropped, not sent wrong.
                    monitor.selectFields = mapped
                }
                if let gone {
                    monitor.lastError = missingError(gone)
                    monitor.missingNamespaceUri = uri(gone)
                    outcome.missingNamespaces.insert(uri(gone))
                }
                plan[s].eventMonitors[m] = monitor
            }
        }
        // Marked nodes (change logging) follow their namespace too; those of
        // a vanished namespace are kept as nsu= until it is back.
        let remapped = loggedNodeIds.map { text -> String in
            guard let nodeId = OPCUANodeId.parse(text) else { return text }
            return NamespaceRemap.remap(nodeId, with: table)?.toString() ?? nodeId.expandedString(namespaces: old)
        }
        if Set(remapped) != loggedNodeIds {
            loggedNodeIds = Set(remapped)
            saveLoggedNodes()
        }
        namespaceTableGeneration += 1
        noteAddressSpaceChanged()
        logEntry(.connection, String(localized: "The server's namespace table changed"),
                 details: table.sorted { $0.key < $1.key }
                    .map { "ns=\($0.key) → \($0.value.map { "ns=\($0)" } ?? "–")" }.joined(separator: ", "))
    }

    /// Items whose namespace had vanished: back when the URI is on the server
    /// again (at its new index); until then they wait (no create attempts,
    /// the retry passes read the table again).
    private func resolveMissingNamespaces(in namespaces: [String]) {
        func index(of uri: String?) -> UInt16? {
            uri.flatMap { namespaces.firstIndex(of: $0) }.flatMap { UInt16(exactly: $0) }
        }
        var resolved = false
        for s in plan.indices {
            for i in plan[s].items.indices where plan[s].items[i].missingNamespaceUri != nil {
                guard let found = index(of: plan[s].items[i].missingNamespaceUri) else { continue }
                plan[s].items[i].nodeId = plan[s].items[i].nodeId.withNamespaceIndex(found)
                plan[s].items[i].missingNamespaceUri = nil
                plan[s].items[i].lastError = nil
                plan[s].items[i].failedAttempts = 0
                resolved = true
            }
            for m in plan[s].eventMonitors.indices where plan[s].eventMonitors[m].missingNamespaceUri != nil {
                guard let found = index(of: plan[s].eventMonitors[m].missingNamespaceUri) else { continue }
                if let type = plan[s].eventMonitors[m].ofType {
                    plan[s].eventMonitors[m].ofType = type.withNamespaceIndex(found)
                }
                plan[s].eventMonitors[m].missingNamespaceUri = nil
                plan[s].eventMonitors[m].lastError = nil
                plan[s].eventMonitors[m].failedAttempts = 0
                resolved = true
            }
        }
        resolveLoggedNodes(in: namespaces)
        if resolved { planChanged(structure: false) }
    }

    /// Marked nodes kept as nsu= (their namespace was missing) get their
    /// index back once the URI is on the server.
    private func resolveLoggedNodes(in namespaces: [String]) {
        let resolved = Set(loggedNodeIds.map { text -> String in
            guard text.hasPrefix("nsu="), let nodeId = OPCUANodeId.parse(text, namespaces: namespaces) else { return text }
            return nodeId.toString()
        })
        guard resolved != loggedNodeIds else { return }
        loggedNodeIds = resolved
        saveLoggedNodes()
    }

    /// Rebuilds the live `subscriptions` from the plan and publishes the
    /// id remap first, so consumers can move their keys before the swap.
    private func commitPlan() {
        var previous: [OPCUAMonitoredItem.Key: OPCUAMonitoredItem] = [:]
        for subscription in subscriptions {
            for item in subscription.monitoredItems { previous[item.id] = item }
        }
        remapSequence += 1
        var remap = MonitoredItemRemap(sequence: remapSequence)
        var live: [OPCUASubscription] = []
        for s in plan.indices {
            var spec = plan[s]
            if let shown = spec.publishedId, let id = spec.liveId, shown != id { remap.subscriptions[shown] = id }
            if spec.liveId != nil || spec.lostReason != nil {
                live.append(Self.liveSubscription(spec, previous: previous, uncommitted: uncommittedValues))
            }
            // A lost subscription stays visible under its old id until it is back.
            let keepsShownKeys = spec.liveId == nil && spec.lostReason != nil
            for i in spec.items.indices {
                guard !keepsShownKeys else { continue }
                if let shown = spec.items[i].publishedKey {
                    if let key = spec.items[i].liveKey {
                        if key != shown { remap.items[shown] = key }
                    } else {
                        remap.removed.insert(shown)
                    }
                }
                spec.items[i].publishedKey = spec.items[i].liveKey
                // From now on the rows carry the new ids.
                if let handle = spec.items[i].clientHandle, let key = spec.items[i].liveKey,
                   uncommittedValues[handle] != nil {
                    clientHandleToKey[handle] = key
                }
            }
            for m in spec.eventMonitors.indices {
                if let shown = spec.eventMonitors[m].publishedKey {
                    if let key = spec.eventMonitors[m].liveKey {
                        if key != shown { remap.items[shown] = key }
                    } else {
                        remap.removed.insert(shown)
                    }
                }
                spec.eventMonitors[m].publishedKey = spec.eventMonitors[m].liveKey
            }
            if !keepsShownKeys { spec.publishedId = spec.liveId }
            plan[s] = spec
        }
        if let defaultId = defaultSubscriptionId {
            let mapped = remap.mapSubscription(defaultId)
            adjustDefaultSubscription(live.contains { $0.id == mapped && $0.lostReason == nil } ? mapped : nil)
        }
        if !remap.isEmpty { monitoredItemRemap = remap }
        uncommittedValues = [:]
        subscriptions = live
        planChanged()
        restoreRememberedDefaultSubscription()
    }

    /// Log line and toast for a finished restore.
    private func report(_ outcome: RestoreOutcome, newSession: Bool) {
        let details = outcome.failures.joined(separator: "\n")
        let waiting = pendingRestore.filter { $0.kind != .subscription }.count
        if outcome.movedNodes > 0 || !outcome.missingNamespaces.isEmpty {
            var message = String(localized: "\(outcome.movedNodes) monitored items were moved to their new namespace index.")
            if !outcome.missingNamespaces.isEmpty {
                message += "\n" + String(localized: "Missing namespaces: \(outcome.missingNamespaces.sorted().joined(separator: ", "))")
            }
            ToastManager.shared.warning(String(localized: "The server's namespace table changed"), message: message)
        }
        if newSession {
            let summary = waiting == 0
                ? String(localized: "Connection restored: \(outcome.restoredItems) monitored items re-created")
                : String(localized: "Connection restored, \(waiting) monitored items could not be re-created")
            logEntry(.connection, summary, details: details)
            guard isConnected else { return }
            if waiting == 0 {
                ToastManager.shared.success(summary)
            } else {
                ToastManager.shared.warning(summary, message: details.isEmpty
                    ? String(localized: "They are retried automatically.")
                    : details + "\n" + String(localized: "They are retried automatically."))
            }
            return
        }
        for restored in outcome.restoredSubscriptions {
            let summary = restored.old.map {
                String(localized: "Subscription \($0) re-created as \(restored.new): \(restored.items) monitored items")
            } ?? String(localized: "Subscription \(restored.new) re-created: \(restored.items) monitored items")
            logEntry(.connection, summary, details: details)
            ToastManager.shared.success(summary)
        }
        let lateItems = outcome.restoredItems - outcome.restoredSubscriptions.reduce(0) { $0 + $1.items }
        if lateItems > 0 {
            let summary = String(localized: "\(lateItems) waiting monitored items re-created")
            logEntry(.connection, summary)
            ToastManager.shared.success(summary)
        }
        if outcome.failedItems > 0 && outcome.restoredItems == 0 && outcome.restoredSubscriptions.isEmpty
            && retryBackoffIndex == 0 {
            ToastManager.shared.warning(
                String(localized: "\(outcome.failedItems) monitored items could not be re-created"), message: details)
        }
    }

    /// Waiting work is retried with a growing delay (5 s … 60 s) while the
    /// session lives; progress resets the delay.
    private func scheduleRetryIfNeeded(progress: Bool) {
        retryTask?.cancel()
        retryTask = nil
        guard hasRestorableWork, client != nil, connectionState.isConnected else {
            retryBackoffIndex = 0
            return
        }
        if progress { retryBackoffIndex = 0 }
        let delay = Self.retryDelays[min(retryBackoffIndex, Self.retryDelays.count - 1)]
        retryBackoffIndex += 1
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            self.requestPendingRestore()
        }
    }

    /// No session right now: stop and keep the rest for the next one.
    private static func isConnectionLoss(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        return OPCUAStatusCode(error: error)?.isConnectionLoss ?? false
    }

    // Server state

    private func loadServerInfo() async {
        guard let channel = try? channel() else { return }
        // Server info is optional, don't fail.
        if let info = try? await channel.call({ try $0.getServerInfo() }) {
            serverInfo = OPCUAServerInfo(from: info)
        }
    }

    /// Reads the NamespaceArray; nil when it could not be read (the previous
    /// table is kept then).
    @discardableResult
    private func loadNamespaceArray() async -> [String]? {
        guard let channel = try? channel(),
              let namespaces = try? await channel.call({ try $0.getNamespaceArray() }),
              !namespaces.isEmpty else { return nil }
        namespaceArray = namespaces
        return namespaces
    }

    /// Reads Server.ServerCapabilities plus the feature hints shown in Server Info.
    private func loadServerCapabilities() async {
        let valueIds: [UInt32] = [
            2269, 2271, 2272, 2735, 2736, 2737, 11702, 11703, 12911,       // capabilities
            11705, 11707, 11710, 11709, 11711, 11712, 11713, 11714,        // operation limits
            12165, 12166, 12167, 12168,
            11193, 11242, 2994                                             // history, auditing
        ]
        guard let rows = try? await readAttributes([13], of: valueIds.map { OPCUANodeId(numericId: $0) }),
              rows.count == valueIds.count else { return }
        var values: [UInt32: VariantValue] = [:]
        for (id, row) in zip(valueIds, rows) where row[0].isGood { values[id] = row[0].value.typedValue }
        func number(_ id: UInt32) -> Double? { values[id]?.numericValue }
        func limit(_ id: UInt32) -> UInt32 { number(id).map { UInt32(clamping: Int64($0)) } ?? 0 }
        func strings(_ id: UInt32) -> [String] {
            guard case .array(let items)? = values[id] else { return [] }
            return items.compactMap { if case .string(let s) = $0 { s } else { nil } }
        }

        var caps = ServerCapabilities()
        caps.serverProfiles = strings(2269)
        caps.localeIdArray = strings(2271)
        caps.minSupportedSampleRate = number(2272) ?? 0
        caps.maxBrowseContinuationPoints = UInt16(clamping: Int(number(2735) ?? 0))
        caps.maxQueryContinuationPoints = UInt16(clamping: Int(number(2736) ?? 0))
        caps.maxHistoryContinuationPoints = UInt16(clamping: Int(number(2737) ?? 0))
        caps.maxArrayLength = limit(11702)
        caps.maxStringLength = limit(11703)
        caps.maxByteStringLength = limit(12911)
        caps.operationLimitsReported = [11705, 11707, 11710, 11714].contains { values[$0] != nil }
        caps.operationLimits.maxNodesPerRead = limit(11705)
        caps.operationLimits.maxNodesPerWrite = limit(11707)
        caps.operationLimits.maxNodesPerMethodCall = limit(11709)
        caps.operationLimits.maxNodesPerBrowse = limit(11710)
        caps.operationLimits.maxNodesPerRegisterNodes = limit(11711)
        caps.operationLimits.maxNodesPerTranslateBrowsePaths = limit(11712)
        caps.operationLimits.maxNodesPerNodeManagement = limit(11713)
        caps.operationLimits.maxMonitoredItemsPerCall = limit(11714)
        caps.operationLimits.maxNodesPerHistoryReadData = limit(12165)
        caps.operationLimits.maxNodesPerHistoryReadEvents = limit(12166)
        caps.operationLimits.maxNodesPerHistoryUpdateData = limit(12167)
        caps.operationLimits.maxNodesPerHistoryUpdateEvents = limit(12168)
        caps.supportsAudit = number(2994) == 1

        // EventNotifier (attribute 12) of the Server object; the read also
        // tells whether the PublishSubscribe object exists.
        let notifierRows = try? await readAttributes([12], of: [OPCUANodeId(numericId: 2253), OPCUANodeId(numericId: 14443)])
        let serverNotifier = notifierRows?.first.flatMap { $0[0].isGood ? $0[0].value.typedValue.numericValue : nil } ?? 0
        let notifierBits = UInt8(clamping: Int(serverNotifier))
        let profiles = caps.serverProfiles.joined(separator: " ")
        caps.supportsEvents = notifierBits & 0x01 != 0
        caps.supportsHistorizing = number(11193) == 1 || number(11242) == 1 || notifierBits & 0x04 != 0
        caps.supportsAlarms = profiles.contains("/AC") || profiles.localizedCaseInsensitiveContains("Alarm")
        caps.supportsPubSub = notifierRows?.last?[0].isGood == true || profiles.contains("PubSub")
        caps.supportsRoleBasedSecurity = profiles.contains("UserRole")
        serverCapabilities = caps
    }

    // Default subscription memory

    private static let defaultSubscriptionKey = "defaultSubscriptionByServer"

    /// Sets `defaultSubscriptionId` without remembering it as the user's choice.
    private func adjustDefaultSubscription(_ id: UInt32?) {
        guard defaultSubscriptionId != id else { return }
        adjustingDefaultSubscription = true
        defaultSubscriptionId = id
        adjustingDefaultSubscription = false
    }

    /// Position among the subscriptions and requested publishing interval of
    /// the user's target, stored as "<position>:<interval>". Plan and server
    /// ids are new with every session and launch; these come back when the
    /// user creates the same subscriptions again.
    private struct RememberedTarget: Equatable {
        var position: Int
        let publishingInterval: Double

        init(position: Int, publishingInterval: Double) {
            self.position = position
            self.publishingInterval = publishingInterval
        }

        init?(_ text: String) {
            let parts = text.split(separator: ":")
            guard parts.count == 2, let position = Int(parts[0]), position >= 0,
                  let interval = Double(parts[1]), interval.isFinite else { return nil }
            self.init(position: position, publishingInterval: interval)
        }

        var text: String { "\(position):\(publishingInterval)" }
    }

    private var rememberedTargets: [String: String] {
        get { defaults.dictionary(forKey: Self.defaultSubscriptionKey) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: Self.defaultSubscriptionKey) }
    }

    /// The user picked a target (or cleared it): saved for this endpoint URL.
    private func rememberDefaultSubscription() {
        guard let url = currentEndpointUrl else { return }
        if let id = defaultSubscriptionId, let position = plan.firstIndex(where: { $0.liveId == id }) {
            rememberedTargets[url] = RememberedTarget(position: position,
                                                      publishingInterval: plan[position].publishingInterval).text
        } else {
            rememberedTargets.removeValue(forKey: url)
        }
    }

    /// A subscription left the plan: the remembered target goes with it, or
    /// moves up when it was behind it.
    private func rememberedTargetRemoved(at position: Int) {
        guard let url = currentEndpointUrl, let text = rememberedTargets[url],
              var target = RememberedTarget(text), target.position >= position else { return }
        if target.position == position {
            rememberedTargets.removeValue(forKey: url)
        } else {
            target.position -= 1
            rememberedTargets[url] = target.text
        }
    }

    /// Re-selects the remembered target once a live subscription at its
    /// position has its publishing interval (after a restore, or when the
    /// user creates it again).
    private func restoreRememberedDefaultSubscription() {
        guard defaultSubscriptionId == nil, let url = currentEndpointUrl,
              let target = rememberedTargets[url].flatMap(RememberedTarget.init),
              plan.indices.contains(target.position) else { return }
        let spec = plan[target.position]
        guard spec.publishingInterval == target.publishingInterval, spec.lostReason == nil,
              let live = spec.liveId else { return }
        adjustDefaultSubscription(live)
    }

    // Moving monitored items

    /// Moves data items to another live subscription: each is created there
    /// with its parameters (sampling, queue, filter, mode, name), then the
    /// source is deleted. Results are 1:1 with `keys` (the item in the target
    /// subscription). An item already in the target stays; an item whose node
    /// the target monitors already is merged into that one, and several keys
    /// of one node share a single new item. Event monitors and
    /// unknown keys fail alone. Consumers follow through `monitoredItemRemap`
    /// (old key -> new key), published before `subscriptions` changes.
    func moveMonitoredItems(_ keys: [OPCUAMonitoredItem.Key],
                            to subscriptionId: UInt32) async throws -> [Result<OPCUAMonitoredItem, OPCUAError>] {
        _ = try channel()
        guard let target = subscriptions.first(where: { $0.id == subscriptionId && $0.lostReason == nil }) else {
            throw OPCUAError.monitoringFailed(OPCUAStatusCode(code: 0x80280000).explained)
        }
        var outcomes = [Result<OPCUAMonitoredItem, OPCUAError>?](repeating: nil, count: keys.count)
        var requests: [MonitoredItemRequest] = []
        var requestSlots: [Int] = []
        var merged: [(slot: Int, existing: OPCUAMonitoredItem)] = []
        /// Later keys of a node already requested here share its new item.
        var followers: [(slot: Int, request: Int)] = []
        var requestByNode: [OPCUANodeId: Int] = [:]
        let targetByNode = Dictionary(target.monitoredItems.map { ($0.nodeId, $0) }, uniquingKeysWith: { first, _ in first })
        // Built once so moving thousands of items stays linear.
        let targetById = Dictionary(target.monitoredItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var specByKey: [OPCUAMonitoredItem.Key: MonitoredItemSpec] = [:]
        for item in plan.lazy.flatMap(\.items) {
            if let key = item.liveKey, specByKey[key] == nil { specByKey[key] = item }
        }
        for (slot, key) in keys.enumerated() {
            if key.subscriptionId == subscriptionId, let item = targetById[key] {
                outcomes[slot] = .success(item)
                continue
            }
            guard let spec = specByKey[key] else {
                outcomes[slot] = .failure(.monitoringFailed(String(localized: "Only live data items can be moved.")))
                continue
            }
            if let existing = targetByNode[spec.nodeId] {
                merged.append((slot, existing))
                continue
            }
            if let request = requestByNode[spec.nodeId] {
                followers.append((slot, request))
                continue
            }
            requestByNode[spec.nodeId] = requests.count
            requests.append(MonitoredItemRequest(nodeId: spec.nodeId, displayName: spec.displayName,
                                                 samplingInterval: spec.samplingInterval, queueSize: spec.queueSize,
                                                 discardOldest: spec.discardOldest, filter: spec.filter, mode: spec.mode))
            requestSlots.append(slot)
        }
        let created = requests.isEmpty ? [] : try await createMonitoredItems(requests, subscriptionId: subscriptionId)
        var moved: [OPCUAMonitoredItem.Key: OPCUAMonitoredItem.Key] = [:]
        for (slot, outcome) in zip(requestSlots, created) {
            outcomes[slot] = outcome
            if case .success(let item) = outcome { moved[keys[slot]] = item.id }
        }
        for (slot, existing) in merged {
            outcomes[slot] = .success(existing)
            moved[keys[slot]] = existing.id
        }
        for (slot, request) in followers where created.indices.contains(request) {
            outcomes[slot] = created[request]
            if case .success(let item) = created[request] { moved[keys[slot]] = item.id }
        }
        guard !moved.isEmpty else { return outcomes.map { $0 ?? .failure(.monitoringFailed("")) } }
        // Consumers move their per-item state before the sources disappear.
        remapSequence += 1
        var remap = MonitoredItemRemap(sequence: remapSequence)
        remap.items = moved
        monitoredItemRemap = remap
        do {
            try await deleteMonitoredItems(Array(moved.keys))
        } catch {
            // The copies are live; a source the server kept is shown as before.
            logEntry(.error, String(localized: "Moved items could not be removed from their old subscription"),
                     details: OPCUAError.describe(error))
        }
        return outcomes.map { $0 ?? .failure(.monitoringFailed("")) }
    }

    // Service-owned monitoring

    /// Watches `nodes` in a hidden subscription of the service: every value
    /// the server queues (`queueSize`, discardOldest = false) arrives in
    /// `ValueWatch.values`, so two transitions within one publishing interval
    /// are not merged. Not shown in `subscriptions`, not in the plan, not
    /// recorded. Re-created after `reconnectPreservingSubscriptions`, an
    /// automatic reconnect (also a new session) and a lost hidden
    /// subscription; ends on any other connect, on disconnect and when the
    /// watch is cancelled or released. Throws when no node could be monitored.
    func watchValues(_ nodes: [OPCUANodeId], samplingInterval: Double = 0,
                     queueSize: UInt32 = 10) async throws -> ValueWatch {
        _ = try channel()
        guard !nodes.isEmpty else {
            throw OPCUAError.monitoringFailed(String(localized: "No nodes to watch."))
        }
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: [OPCUANodeId: [OPCUADataValue]].self,
                                                            bufferingPolicy: .bufferingNewest(1000))
        watches[id] = WatchSpec(nodes: nodes, samplingInterval: max(samplingInterval, 0),
                                queueSize: max(queueSize, 1), isInternal: false,
                                deliver: { continuation.yield($0) }, finish: { continuation.finish() })
        let failures: [OPCUANodeId: OPCUAStatusCode]
        do {
            failures = try await createWatchItems(id)
        } catch {
            await stopWatch(id)
            throw error
        }
        if failures.count == Set(nodes).count, let first = failures.values.first {
            await stopWatch(id)
            throw OPCUAError.monitoringFailed(first.explained)
        }
        let stop: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in await self?.stopWatch(id) }
        }
        continuation.onTermination = { _ in stop() }
        return ValueWatch(id: id, values: stream, failedNodes: failures, stop: stop)
    }

    /// Number of watches (UI and internal) the service keeps (tests).
    var watchCount: Int { watches.count }

    /// The hidden subscription exists on the server (tests).
    var hasHiddenSubscription: Bool { hiddenSubscriptionId != nil }

    /// Waits until the hidden subscription of the current session is set up
    /// (server status, model changes, re-created watches).
    func hiddenMonitoringReady() async {
        await hiddenRestoreTask?.value
    }

    /// Ends a watch: its items are deleted on the server (best effort) and its
    /// stream finishes. When nothing else is left in the hidden subscription
    /// (no watch, no model change monitor) the subscription goes too.
    private func stopWatch(_ id: UUID) async {
        guard let spec = watches.removeValue(forKey: id) else { return }
        for handle in spec.handles.keys { watchHandles.removeValue(forKey: handle) }
        spec.finish()
        guard let subscriptionId = hiddenSubscriptionId, let channel = try? channel() else { return }
        if watches.isEmpty, modelChangeHandles.isEmpty {
            // Its items go with it; a later watch creates a new one.
            hiddenSubscriptionId = nil
            _ = try? await channel.call { try $0.deleteSubscription(subscriptionId) }
            return
        }
        guard !spec.itemIds.isEmpty else { return }
        let ids = spec.itemIds.map { NSNumber(value: $0) }
        _ = try? await channel.call { try $0.deleteMonitoredItems(ids, fromSubscription: subscriptionId, maxPerCall: 0) }
    }

    /// Finishes every UI watch (disconnect, another server).
    private func finishWatches() {
        for (id, spec) in watches where !spec.isInternal {
            for handle in spec.handles.keys { watchHandles.removeValue(forKey: handle) }
            watches.removeValue(forKey: id)
            spec.finish()
        }
    }

    /// Creates the items of a watch in the hidden subscription; the nodes the
    /// server refused, with their status.
    @discardableResult
    private func createWatchItems(_ id: UUID) async throws -> [OPCUANodeId: OPCUAStatusCode] {
        let channel = try channel()
        let generation = hiddenGeneration
        // A restore pass skips a watch whose items are being created.
        creatingWatches.insert(id)
        defer { creatingWatches.remove(id) }
        let subscriptionId: UInt32
        do {
            subscriptionId = try await ensureHiddenSubscription()
        } catch is CancellationError where watches[id] != nil && generation != hiddenGeneration && client != nil {
            // A new session started meanwhile: create the items there.
            return try await createWatchItems(id)
        }
        guard var spec = watches[id] else { return [:] }
        guard generation == hiddenGeneration else { return client == nil ? [:] : try await createWatchItems(id) }
        let handles = spec.nodes.map { _ in takeClientHandle() }
        // Registered first, so the first notification already finds its watch.
        for (handle, node) in zip(handles, spec.nodes) {
            watchHandles[handle] = id
            spec.handles[handle] = node
        }
        watches[id] = spec
        let nodes = spec.nodes.map { $0.toObjC() }
        let sampling = spec.samplingInterval, queue = spec.queueSize
        let maxPerCall = serverCapabilities.operationLimits.maxMonitoredItemsPerCall
        let results: [OPCMonitoredItemResult]
        do {
            results = try await channel.call { client in
                let parameters = handles.map { handle -> OPCMonitoringParameters in
                    let params = OPCMonitoringParameters.default()
                    params.samplingInterval = sampling
                    params.queueSize = queue
                    params.discardOldest = false
                    params.clientHandle = handle
                    return params
                }
                return try client.createMonitoredItems(forNodes: nodes, inSubscription: subscriptionId,
                                                       withParameters: parameters, maxPerCall: maxPerCall)
            }
        } catch {
            for handle in handles { watchHandles.removeValue(forKey: handle) }
            watches[id]?.handles = [:]
            throw OPCUAError.monitoringFailed(OPCUAError.describe(error))
        }
        // Cancelled or a new session meanwhile: the items are orphans.
        guard watches[id] != nil, generation == hiddenGeneration else {
            for handle in handles { watchHandles.removeValue(forKey: handle) }
            let orphans = results.filter { $0.isGood() }.map(\.monitoredItemId)
            if generation == hiddenGeneration { deleteHiddenOrphans(orphans) }
            // The restore pass skipped this watch while it was being created.
            if watches[id] != nil, client != nil {
                watches[id]?.handles = [:]
                return try await createWatchItems(id)
            }
            return [:]
        }
        var failures: [OPCUANodeId: OPCUAStatusCode] = [:]
        var itemIds: [UInt32] = []
        for ((handle, node), result) in zip(zip(handles, spec.nodes), results) {
            if result.isGood() {
                itemIds.append(result.monitoredItemId)
            } else {
                watchHandles.removeValue(forKey: handle)
                watches[id]?.handles.removeValue(forKey: handle)
                failures[node] = OPCUAStatusCode(code: result.status.code)
            }
        }
        watches[id]?.itemIds = itemIds
        return failures
    }

    private func deleteHiddenOrphans(_ ids: [UInt32]) {
        guard let subscriptionId = hiddenSubscriptionId, !ids.isEmpty else { return }
        deleteOrphans(ids, in: subscriptionId)
    }

    /// The hidden subscription of this session, created once (concurrent
    /// callers share the creation).
    private func ensureHiddenSubscription() async throws -> UInt32 {
        if let hiddenSubscriptionId { return hiddenSubscriptionId }
        if let pending = hiddenSubscriptionCreation { return try await pending.value }
        let generation = hiddenGeneration
        let spec = SubscriptionSpec(publishingInterval: Self.hiddenPublishingInterval,
                                    lifetimeCount: AppSettings.defaultLifetimeCount,
                                    maxKeepAliveCount: AppSettings.defaultMaxKeepAliveCount,
                                    maxNotificationsPerPublish: 0, priority: 0, publishingEnabled: true)
        let task = Task { try await self.createSubscriptionOnServer(spec, mayTakeHiddenSlot: false).subscriptionId }
        hiddenSubscriptionCreation = task
        let id: UInt32
        do {
            id = try await task.value
        } catch {
            if hiddenSubscriptionCreation == task { hiddenSubscriptionCreation = nil }
            throw OPCUAError.subscriptionFailed(OPCUAError.describe(error))
        }
        if hiddenSubscriptionCreation == task { hiddenSubscriptionCreation = nil }
        guard generation == hiddenGeneration else { throw CancellationError() }
        hiddenSubscriptionId = id
        return id
    }

    /// Drops what the hidden subscription had on the old session (it died with it).
    private func resetHiddenMonitoring() {
        hiddenRestoreTask?.cancel()
        hiddenRestoreTask = nil
        statusPollTask?.cancel()
        statusPollTask = nil
        hiddenGeneration &+= 1
        hiddenSubscriptionId = nil
        hiddenSubscriptionCreation = nil
        watchHandles = [:]
        modelChangeHandles = []
        addressSpaceChangeTask?.cancel()
        addressSpaceChangeTask = nil
        addressSpaceChangePending = false
        statusSecondsTillShutdown = 0
        statusShutdownReason = ""
        for id in watches.keys {
            watches[id]?.handles = [:]
            watches[id]?.itemIds = []
        }
        if let statusId = serverStatusWatchId {
            watches.removeValue(forKey: statusId)
            serverStatusWatchId = nil
        }
    }

    /// A new session, or the hidden subscription was lost: server status,
    /// model change monitors and every watch are created again.
    private func restoreHiddenMonitoring() {
        resetHiddenMonitoring()
        serverShutdown = nil
        let generation = hiddenGeneration
        hiddenRestoreTask = Task { [weak self] in
            await self?.createHiddenMonitoring(generation: generation)
        }
    }

    private func createHiddenMonitoring(generation: Int) async {
        // The user's plan takes the server's subscription slots first
        // (servers with a small MaxSubscriptionsPerSession).
        await restoreTask?.value
        guard client != nil, connectionState.isConnected, generation == hiddenGeneration else { return }
        if monitorsServerStatus {
            let id = UUID()
            serverStatusWatchId = id
            watches[id] = WatchSpec(nodes: Self.serverStatusNodes, samplingInterval: 1000, queueSize: 1,
                                    isInternal: true,
                                    deliver: { [weak self] in self?.applyServerStatus($0) }, finish: {})
            do {
                _ = try await createWatchItems(id)
                if serverCapabilities.supportsEvents { await createModelChangeMonitors(generation: generation) }
            } catch {
                guard generation == hiddenGeneration else { return }
                // No hidden subscription (subscription limit reached, no
                // subscription support) or no items: read the status instead.
                watches.removeValue(forKey: id)
                serverStatusWatchId = nil
                logEntry(.subscription, String(localized: "The server status is read periodically"),
                         details: OPCUAError.describe(error))
                startServerStatusPolling()
            }
        }
        for id in watches.keys where id != serverStatusWatchId && !creatingWatches.contains(id) {
            guard generation == hiddenGeneration, !Task.isCancelled else { return }
            if watches[id]?.handles.isEmpty == true { _ = try? await createWatchItems(id) }
        }
    }

    /// The server's subscription limit is reached and the hidden subscription
    /// holds only the service's own monitors: it gives its slot to the user,
    /// ServerStatus is polled instead and model change events are no longer
    /// watched. True when the slot was freed.
    private func yieldHiddenSubscriptionSlot() async -> Bool {
        guard let subscriptionId = hiddenSubscriptionId, !watches.values.contains(where: { !$0.isInternal }),
              let channel = try? channel() else { return false }
        resetHiddenMonitoring()
        logEntry(.subscription, String(localized: "The server allows no further subscription; its status is now read periodically"))
        startServerStatusPolling()
        do {
            try await channel.call { try $0.deleteSubscription(subscriptionId) }
            return true
        } catch {
            return false
        }
    }

    /// ServerStatus by Read every few seconds, for sessions without the
    /// hidden subscription; ends with the session (`resetHiddenMonitoring`).
    private func startServerStatusPolling() {
        statusPollTask?.cancel()
        let generation = hiddenGeneration
        statusPollTask = Task { [weak self] in
            // Not retained across the pause.
            while !Task.isCancelled {
                guard await self?.readServerStatus(generation: generation) != nil else { return }
                try? await Task.sleep(for: Self.statusPollInterval)
            }
        }
    }

    /// One Read of the server status nodes, applied like a watch batch.
    private func readServerStatus(generation: Int) async {
        guard generation == hiddenGeneration, connectionState.isConnected else { return }
        let nodes = Self.serverStatusNodes
        guard let values = try? await readValues(of: nodes), values.count == nodes.count,
              generation == hiddenGeneration, !Task.isCancelled else { return }
        applyServerStatus(Dictionary(uniqueKeysWithValues: zip(nodes, values.map { [$0] })))
    }

    /// GeneralModelChangeEvents (BaseModelChangeEventType and subtypes) and
    /// SemanticChangeEvents of the Server object.
    private func createModelChangeMonitors(generation: Int) async {
        guard let channel = try? channel(), let subscriptionId = try? await ensureHiddenSubscription() else { return }
        for type in [OPCUANodeId(numericId: 2132), OPCUANodeId(numericId: 2738)] {
            guard generation == hiddenGeneration else { return }
            let handle = takeClientHandle()
            modelChangeHandles.insert(handle)
            let objcType = type.toObjC()
            let result = try? await channel.call { client in
                let params = OPCMonitoringParameters.default()
                params.samplingInterval = 0
                params.queueSize = 100
                params.clientHandle = handle
                return try client.createEventMonitor(forNode: OPCNodeId.serverNode(), inSubscription: subscriptionId,
                                                     with: params, ofTypeEventTypeId: objcType,
                                                     selectFields: ["EventType"], whereField: nil, whereOp: -1,
                                                     whereValue: nil)
            }
            if result?.isGood() != true { modelChangeHandles.remove(handle) }
        }
    }

    /// Values of the server status watch (State 2259, SecondsTillShutdown
    /// 2992, ShutdownReason 2993); a batch may carry only some of them.
    /// Internal for tests.
    func applyServerStatus(_ values: [OPCUANodeId: [OPCUADataValue]], now: Date = .now) {
        func last(_ id: UInt32) -> VariantValue? {
            guard let value = values[OPCUANodeId(numericId: id)]?.last, !value.status.isBad else { return nil }
            return value.value.typedValue
        }
        if let state = Self.wholeNumber(last(2259)) { serverState = Int32(clamping: state) }
        let newSeconds = Self.wholeNumber(last(2992)).map { UInt32(clamping: max($0, 0)) }
        if let newSeconds { statusSecondsTillShutdown = newSeconds }
        if let reason = last(2993) { statusShutdownReason = reason.isNull ? "" : reason.description }
        guard serverState == 4 || statusSecondsTillShutdown > 0 else {
            serverShutdown = nil
            return
        }
        // A new countdown value restarts the clock; State alone keeps it.
        let announcedAt = newSeconds != nil || serverShutdown == nil ? now : serverShutdown?.announcedAt ?? now
        let notice = ServerShutdownNotice(secondsTillShutdown: statusSecondsTillShutdown,
                                          reason: statusShutdownReason, announcedAt: announcedAt)
        if serverShutdown == nil {
            logEntry(.connection, String(localized: "The server announced a shutdown"), details: notice.reason)
        }
        if notice != serverShutdown { serverShutdown = notice }
    }

    /// A server value as a whole number that cannot trap: NaN, infinities and
    /// non-numeric values are nil, anything out of range is clamped.
    static func wholeNumber(_ value: VariantValue?) -> Int64? {
        switch value {
        case .int64(let v): return v
        case .uint64(let v): return Int64(clamping: v)
        default:
            guard let number = value?.numericValue, number.isFinite else { return nil }
            let whole = number.rounded(.towardZero)
            return Int64(exactly: whole) ?? (whole < 0 ? .min : .max)
        }
    }

    /// Something changed the address space. Bursts (a model change event per
    /// node) bump once at once and once more after a second.
    func noteAddressSpaceChanged() {
        guard addressSpaceChangeTask == nil else {
            addressSpaceChangePending = true
            return
        }
        addressSpaceGeneration &+= 1
        addressSpaceChangeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            self.addressSpaceChangeTask = nil
            if self.addressSpaceChangePending {
                self.addressSpaceChangePending = false
                self.noteAddressSpaceChanged()
            }
        }
    }

    private func takeClientHandle() -> UInt32 {
        let handle = nextClientHandle
        nextClientHandle &+= 1
        if nextClientHandle == 0 { nextClientHandle = 1 }
        return handle
    }

    // Utilities

    func clearRecentDataChanges() {
        recentDataChanges.removeAll()
        latestDataChanges = []
    }

    func clearRecentEvents() {
        recentEvents.removeAll()
        latestEvents = []
    }

    func clearLastError() {
        lastError = nil
    }
}

// Error Types

enum OPCUAError: LocalizedError {
    case notConnected
    case initializationFailed(String)
    case connectionFailed(String)
    case discoveryFailed(String)
    case browseFailed(String)
    case readFailed(String)
    case writeFailed(String)
    case methodCallFailed(String)
    case subscriptionFailed(String)
    case monitoringFailed(String)
    case operationFailed(String)
    /// The connection is read-only (`OPCUAService.isReadOnly`).
    case readOnly

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return String(localized: "Not connected to server")
        case .initializationFailed(let message):
            return String(localized: "Initialization failed: \(message). The app can still be used for NodeSet editing.")
        case .connectionFailed(let message):
            return String(localized: "Connection failed: \(message)")
        case .discoveryFailed(let message):
            return String(localized: "Discovery failed: \(message)")
        case .browseFailed(let message):
            return String(localized: "Browse failed: \(message)")
        case .readFailed(let message):
            return String(localized: "Read failed: \(message)")
        case .writeFailed(let message):
            return String(localized: "Write failed: \(message)")
        case .methodCallFailed(let message):
            return String(localized: "Method call failed: \(message)")
        case .subscriptionFailed(let message):
            return String(localized: "Subscription failed: \(message)")
        case .monitoringFailed(let message):
            return String(localized: "Monitoring failed: \(message)")
        case .operationFailed(let message):
            return String(localized: "Operation failed: \(message)")
        case .readOnly:
            return String(localized: "This connection is read-only: writing, method calls, node management and history updates are turned off.")
        }
    }

    /// User-facing text for an error from the bridge: the localized
    /// explanation of its OPC UA status ("BadNotWritable (0x803B0000): The
    /// node is not writable.") plus the technical detail, else the error's own
    /// description (bridge-internal errors are localized at the source).
    static func describe(_ error: any Error) -> String {
        if let opcuaError = error as? OPCUAError, let text = opcuaError.errorDescription { return text }
        let ns = error as NSError
        guard let status = OPCUAStatusCode(error: error) else { return ns.localizedDescription }
        let explained = status.explained
        if let detail = (ns.userInfo[OPCUAErrorDetailKey] as? String).map(technicalTag), !detail.isEmpty,
           !detail.contains(status.name) {
            return "\(explained) (\(detail))"
        }
        return explained
    }

    /// The bridge names the failed service ("CreateSubscription failed"); the
    /// localized explanation already says that it failed, so only the
    /// service name is kept and no English verb ends up in a German message.
    nonisolated static func technicalTag(_ detail: String) -> String {
        let suffix = " failed"
        guard detail.hasSuffix(suffix) else { return detail }
        return String(detail.dropLast(suffix.count))
    }

    var isRecoverable: Bool {
        switch self {
        case .initializationFailed, .notConnected, .readOnly:
            return false
        default:
            return true
        }
    }
}
