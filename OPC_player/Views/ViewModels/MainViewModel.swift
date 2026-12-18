//
//  MainViewModel.swift
//  OPC_player
//
//  Main view model facade coordinating all OPC UA operations.
//  Delegates to specialized sub-ViewModels for each domain.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Combine
import Observation

@Observable
@MainActor
final class MainViewModel {
    // Observable Properties

    // Connection
    var connectionState: OPCUAConnectionState = .disconnected
    var serverUrl: String = "opc.tcp://localhost:4840"
    var selectedEndpoint: OPCUAEndpoint?
    var availableEndpoints: [OPCUAEndpoint] = []
    var configuration = MainViewModel.defaultConfiguration()
    /// True once a URL was actually used this session (discover/connect). Until
    /// then the connection dialog pre-fills the Settings default server URL.
    private(set) var hasUsedServerUrl = false
    /// True once a session was established. A connection that never got
    /// this far is provisional and may be discarded ("Add Server…").
    private(set) var hasEverConnected = false

    // Server Info
    var serverInfo: OPCUAServerInfo?
    var namespaceArray: [String] = []
    var serverCapabilities: ServerCapabilities = ServerCapabilities()

    // Node Browser
    var rootNodes: [BrowseTreeNode] = []
    var selectedNode: BrowseTreeNode?
    var selectedNodeInfo: OPCUANodeInfo?

    // Navigation History (Back/Forward)
    var browseHistory: [BrowseTreeNode] = []
    var historyIndex: Int = -1
    var favoriteNodes: [FavoriteNode] = []
    var recentNodes: [BrowseTreeNode] = []

    // References for selected node
    var nodeReferences: [NodeReference] = []
    var isLoadingReferences: Bool = false

    // Attributes
    var currentNodeValue: OPCUADataValue?
    var isRefreshingValue: Bool = false

    // Methods
    var selectedMethod: OPCUAMethodInfo?

    // Subscriptions
    var subscriptions: [OPCUASubscription] = []

    // Monitoring
    var monitoredItems: [OPCUAMonitoredItem] {
        subscriptions.flatMap { $0.monitoredItems }
    }
    /// Counts for badges: change only when items are added or removed, unlike
    /// `subscriptions`, which every data batch republishes.
    private(set) var subscriptionCount = 0
    private(set) var monitoredItemCount = 0
    var dataChanges: [OPCUADataChange] = []
    var events: [OPCUAEvent] = []

    // UI State
    var isLoading: Bool = false
    /// When non-nil a modal progress overlay is shown with this message.
    /// Used for long-running operations (export, C++ generation, iCloud).
    var busyMessage: String?
    var errorMessage: String?
    var showError: Bool = false

    // Reconnect state (mirrors of OPCUAService).
    var isReconnecting: Bool = false
    /// The automatic reconnect gave up on a permanent error and waits for
    /// `retryReconnectNow()` (mirror of `OPCUAService.isReconnectStopped`).
    private(set) var isReconnectStopped = false
    /// A manual reconnect of a reverse connection failed: Reconnect listens
    /// for the server again (mirror of `OPCUAService.resumesReverseConnect`,
    /// refreshed with every connection state change).
    private(set) var resumesReverseConnect = false
    /// Number of the reconnect attempt now running.
    var reconnectAttempts: Int = 0
    /// Why the last attempt failed, when the next one starts, since when the
    /// connection is down.
    var lastReconnectError: String?
    var nextReconnectAt: Date?
    var disconnectedSince: Date?
    /// Items, event monitors and subscriptions waiting to be re-created.
    var pendingRestoreCount = 0
    /// The server announced a shutdown (mirror of `OPCUAService.serverShutdown`,
    /// kept during the reconnect that usually follows).
    private(set) var serverShutdown: ServerShutdownNotice?
    /// ServerStatus.State, nil without a session (mirror of `OPCUAService.serverState`).
    private(set) var serverState: Int32?
    /// Bumped when the server's address space changed (mirror of
    /// `OPCUAService.addressSpaceGeneration`).
    private(set) var addressSpaceGeneration = 0

    /// Recording to the local history (mirror of
    /// `OPCUAService.persistToDatabase`); setting it switches the service.
    var persistToDatabase = AppSettings.recordHistoryByDefault {
        didSet {
            if opcuaService.persistToDatabase != persistToDatabase { opcuaService.persistToDatabase = persistToDatabase }
        }
    }

    /// Read-only connection (mirror of `OPCUAService.isReadOnly`): Write,
    /// Call, AddNodes/DeleteNodes and HistoryUpdate are refused with
    /// `OPCUAError.readOnly`. Settable before and after connecting.
    var isReadOnly = false {
        didSet {
            if opcuaService.isReadOnly != isReadOnly { opcuaService.isReadOnly = isReadOnly }
        }
    }
    /// Bulk adds running in this connection (subscription id + node id), so
    /// two windows never add the same item twice.
    @ObservationIgnored var monitorRequestsInFlight: Set<String> = []
    @ObservationIgnored var lastPausedTargetHint: Date?

    // Internal Service (accessible by sub-VMs)

    let opcuaService: OPCUAService
    /// Sparklines and pause state of this connection's Data Monitor.
    let monitorStore = MonitorSessionStore()

    /// Set by ConnectionPool: errors of a connection in the background become
    /// toasts naming the server instead of an alert for the visible one.
    var isActiveConnection = true
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    /// Active connect operation, so a new connect/disconnect can cancel and await
    /// an in-flight one instead of racing a second connection attempt.
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    /// Active user-initiated teardown; a later connect waits for it so two
    /// teardowns of the same client never overlap.
    @ObservationIgnored private var disconnectTask: Task<Void, Never>?
    /// Bumped by every connect()/disconnect() call. A call that finds a newer
    /// generation after draining in-flight work was superseded and bails out.
    @ObservationIgnored private var lifecycleGeneration: UInt64 = 0

    // Sub-ViewModels
    // @ObservationIgnored because these are delegation targets, not observable
    // UI state — and `lazy` is incompatible with @Observable's tracked storage.
    // They write back into this VM's tracked properties, which drives the UI.

    @ObservationIgnored private(set) lazy var connectionVM = ConnectionViewModel(main: self)
    @ObservationIgnored private(set) lazy var browseVM = BrowseViewModel(main: self)
    @ObservationIgnored private(set) lazy var favoritesVM = FavoritesViewModel(main: self)
    @ObservationIgnored private(set) lazy var attributeVM = AttributeViewModel(main: self)
    @ObservationIgnored private(set) lazy var methodVM = MethodViewModel(main: self)
    @ObservationIgnored private(set) lazy var subscriptionVM = SubscriptionViewModel(main: self)

    /// Shared editor VM so menu commands (File > New / Open / Save / Export)
    /// and the actual editor window operate on the same project state. One for
    /// the app: every server connection gets the same instance.
    let nodeSetEditorVM: ProfessionalNodeSetEditorViewModel

    /// Shared classic NodeSet editor VM. Previously the classic editor used a
    /// per-view @State instance, so anything modeled there was invisible to the
    /// simulation server and the File-menu exports (which only saw the
    /// professional editor). Sharing it here lets `activeEditableNodeSet`
    /// resolve a single model regardless of which editor the user worked in.
    let classicNodeSetVM: NodeSetEditorViewModel

    /// The currently active NodeSet model as a common `EditableNodeSet`,
    /// resolved across both editors. The simulation server and all exports
    /// read from this so the "model → simulate → connect" loop is closed no
    /// matter which editor produced the model. Prefers the professional editor
    /// when both hold content.
    var activeEditableNodeSet: EditableNodeSet? {
        if let project = nodeSetEditorVM.currentProject {
            return project.toEditableNodeSet()
        }
        return classicNodeSetVM.selectedNodeSet
    }

    /// Human-readable name of the active model for UI labels.
    var activeNodeSetName: String? {
        if let project = nodeSetEditorVM.currentProject { return project.name }
        return classicNodeSetVM.selectedNodeSet?.name
    }

    var hasActiveNodeSet: Bool {
        nodeSetEditorVM.currentProject != nil || classicNodeSetVM.selectedNodeSet != nil
    }

    // Initialization

    /// `defaults` and `database`: where favorites, the recording choice and
    /// recordings live (`.standard`/`.shared` in the app; tests isolate both,
    /// also through `AppSettings.withDefaults` for view models created inside).
    init(nodeSetEditorVM: ProfessionalNodeSetEditorViewModel = ProfessionalNodeSetEditorViewModel(),
         classicNodeSetVM: NodeSetEditorViewModel = NodeSetEditorViewModel(),
         defaults: UserDefaults = AppSettings.defaults, database: DatabaseManager = .shared) {
        self.nodeSetEditorVM = nodeSetEditorVM
        self.classicNodeSetVM = classicNodeSetVM
        opcuaService = OPCUAService(database: database, defaults: defaults)
        setupBindings()
        // Before loading: the lazy favorites VM reads from its own defaults.
        if defaults !== UserDefaults.standard { favoritesVM.defaults = defaults }
        favoritesVM.loadFavorites()
        monitorStore.attach(to: opcuaService)
    }

    /// Short server name for lists and window subtitles.
    var connectionDisplayName: String {
        if let name = serverInfo?.applicationName, !name.isEmpty, isConnected { return name }
        return Self.hostLabel(for: serverUrl)
    }

    /// "host:port" of an opc.tcp URL (the URL itself if it doesn't parse).
    static func hostLabel(for url: String) -> String {
        guard let components = URLComponents(string: url), let host = components.host, !host.isEmpty else {
            return url
        }
        return components.port.map { "\(host):\($0)" } ?? host
    }

    /// Client configuration seeded with the timeout defaults from Settings,
    /// clamped to the same ranges the connection dialog enforces.
    static func defaultConfiguration() -> OPCUAClientConfiguration {
        var config = OPCUAClientConfiguration()
        config.connectTimeout = clampedTimeout(AppSettings.connectTimeout, 1_000...120_000)
        config.requestTimeout = clampedTimeout(AppSettings.requestTimeout, 1_000...600_000)
        config.sessionTimeout = clampedTimeout(AppSettings.sessionTimeout, 10_000...3_600_000)
        return config
    }

    /// Clamp a millisecond value into `range` (UInt32(negative) would trap).
    static func clampedTimeout(_ value: Int, _ range: ClosedRange<Int>) -> UInt32 {
        UInt32(min(max(value, range.lowerBound), range.upperBound))
    }

    /// Mirror OPCUAService state into this VM. OPCUAService stays an
    /// ObservableObject, so its `@Published` publishers drive `.sink` closures
    /// that write @Observable properties here — giving views property-level
    /// change tracking through MainViewModel.
    private func setupBindings() {
        opcuaService.$connectionState
            .sink { [weak self] state in
                guard let self else { return }
                connectionState = state
                if state.isConnected { hasEverConnected = true }
                // Published before the value is stored, after the service
                // has updated what the flag is derived from.
                resumesReverseConnect = !state.isConnected && state != .connecting
                    && opcuaService.resumesReverseConnect
            }
            .store(in: &cancellables)

        opcuaService.$serverInfo
            .sink { [weak self] in self?.serverInfo = $0 }
            .store(in: &cancellables)

        opcuaService.$namespaceArray
            .sink { [weak self] namespaces in
                guard let self else { return }
                self.namespaceArray = namespaces
                // Favorites from 1.x get their server once its namespaces are
                // known, also when no address bar is visible.
                if !namespaces.isEmpty, self.opcuaService.isConnected { self.favoritesVM.serverDidConnect() }
            }
            .store(in: &cancellables)

        opcuaService.$serverCapabilities
            .sink { [weak self] in self?.serverCapabilities = $0 }
            .store(in: &cancellables)

        opcuaService.$subscriptions
            .sink { [weak self] subscriptions in
                guard let self else { return }
                self.subscriptions = subscriptions
                let itemCount = subscriptions.reduce(0) { $0 + $1.monitoredItems.count }
                if self.subscriptionCount != subscriptions.count { self.subscriptionCount = subscriptions.count }
                if self.monitoredItemCount != itemCount { self.monitoredItemCount = itemCount }
            }
            .store(in: &cancellables)

        // The status bar and the Data Points change log need no more than a
        // few updates per second, also when values arrive much faster.
        opcuaService.$recentDataChanges
            .throttle(for: .milliseconds(Self.dataChangesThrottleMs), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] in self?.dataChanges = $0 }
            .store(in: &cancellables)

        opcuaService.$recentEvents
            .sink { [weak self] in self?.events = $0 }
            .store(in: &cancellables)

        opcuaService.$isReconnecting
            .sink { [weak self] in self?.isReconnecting = $0 }
            .store(in: &cancellables)

        opcuaService.$reconnectAttempts
            .sink { [weak self] in self?.reconnectAttempts = $0 }
            .store(in: &cancellables)

        opcuaService.$lastReconnectError
            .sink { [weak self] in self?.lastReconnectError = $0 }
            .store(in: &cancellables)

        opcuaService.$isReconnectStopped
            .removeDuplicates()
            .sink { [weak self] in self?.isReconnectStopped = $0 }
            .store(in: &cancellables)

        opcuaService.$serverShutdown
            .removeDuplicates()
            .sink { [weak self] in self?.serverShutdown = $0 }
            .store(in: &cancellables)

        opcuaService.$serverState
            .removeDuplicates()
            .sink { [weak self] in self?.serverState = $0 }
            .store(in: &cancellables)

        opcuaService.$persistToDatabase
            .removeDuplicates()
            .sink { [weak self] value in
                guard let self, self.persistToDatabase != value else { return }
                self.persistToDatabase = value
            }
            .store(in: &cancellables)

        opcuaService.$isReadOnly
            .removeDuplicates()
            .sink { [weak self] value in
                guard let self, self.isReadOnly != value else { return }
                self.isReadOnly = value
            }
            .store(in: &cancellables)

        // The server's model changed: the server-wide search index is stale.
        opcuaService.$addressSpaceGeneration
            .removeDuplicates()
            .sink { [weak self] generation in
                guard let self, self.addressSpaceGeneration != generation else { return }
                self.addressSpaceGeneration = generation
                self.browseVM.searchIndex.reset()
            }
            .store(in: &cancellables)

        opcuaService.$nextReconnectAt
            .sink { [weak self] in self?.nextReconnectAt = $0 }
            .store(in: &cancellables)

        opcuaService.$disconnectedSince
            .sink { [weak self] in self?.disconnectedSince = $0 }
            .store(in: &cancellables)

        opcuaService.$pendingRestore
            .map(\.count)
            .removeDuplicates()
            .sink { [weak self] in self?.pendingRestoreCount = $0 }
            .store(in: &cancellables)

        // A restarted server reordered its namespaces: the browse tree holds
        // ids of the old table, so it is loaded again.
        opcuaService.$namespaceTableGeneration
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                self.connectionVM.clearBrowseState()
                Task { await self.loadRootNodes() }
            }
            .store(in: &cancellables)

        opcuaService.$lastError
            .sink { [weak self] error in
                if let error = error {
                    self?.presentError(error)
                }
            }
            .store(in: &cancellables)
    }

    /// Minimum spacing of `dataChanges` updates.
    nonisolated static let dataChangesThrottleMs = 200

    // Computed Properties

    var isConnected: Bool { connectionState.isConnected }
    var canGoBack: Bool { historyIndex > 0 }
    var canGoForward: Bool { historyIndex < browseHistory.count - 1 }

    // Connection Facade

    func discoverEndpoints() async {
        hasUsedServerUrl = true
        await connectionVM.discoverEndpoints()
    }

    /// Connect, owning the in-flight connect as a cancellable Task. Every call
    /// takes a new generation, cancels a running connect and drains in-flight
    /// connect/teardown work; only the newest caller then starts a connect, so
    /// rapid connect/disconnect never runs two connection setups in parallel.
    func connect() async {
        hasUsedServerUrl = true
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        connectTask?.cancel()
        await drainLifecycleTasks()
        // Superseded by a newer connect()/disconnect() while draining.
        guard generation == lifecycleGeneration else { return }

        let task = Task { await connectionVM.connect() }
        connectTask = task
        await task.value
        // Only clear the handle if no newer connect replaced it meanwhile.
        if connectTask == task { connectTask = nil }
    }

    func connect(to url: String) async {
        serverUrl = url
        await connect()
    }

    /// Reverse connect as this connection's lifecycle task: a later
    /// connect()/disconnect()/reconnect() (also from the menus) cancels the
    /// wait, and cancelling the caller stops it too.
    func connectReverse(_ parameters: OPCUAService.ReverseConnectParameters) async {
        hasUsedServerUrl = true
        await runLifecycleTask { [connectionVM] in await connectionVM.connectReverse(parameters) }
    }

    /// Reconnect with a changed configuration, keeping every subscription;
    /// owned like `connectReverse(_:)`.
    func reconnect(configuration: OPCUAClientConfiguration) async {
        await runLifecycleTask { [connectionVM] in await connectionVM.reconnect(configuration: configuration) }
    }

    /// Takes a new generation, cancels and drains in-flight lifecycle work,
    /// then runs `work` as the connect task. Unlike connect(), the caller's
    /// cancellation is forwarded (the dialog cancels its own task).
    private func runLifecycleTask(_ work: @escaping @MainActor () async -> Void) async {
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        connectTask?.cancel()
        await drainLifecycleTasks()
        guard generation == lifecycleGeneration, !Task.isCancelled else { return }

        let task = Task { await work() }
        connectTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if connectTask == task { connectTask = nil }
    }

    /// Disconnect and cancel any in-flight connect (also one still in
    /// `.connecting`), so we don't tear down a half-established session or
    /// leave a connect racing the disconnect. A connect issued after this call
    /// supersedes it (the connect replaces the session anyway).
    func disconnect() async {
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        connectTask?.cancel()
        await drainLifecycleTasks()
        guard generation == lifecycleGeneration else { return }

        let task = Task { await connectionVM.disconnect() }
        disconnectTask = task
        await task.value
        if disconnectTask == task { disconnectTask = nil }
    }

    /// Await in-flight connect/teardown tasks until none is left. Loops because
    /// a handle can be replaced while we are suspended.
    private func drainLifecycleTasks() async {
        while true {
            if let task = connectTask {
                await task.value
                if connectTask == task { connectTask = nil }
            } else if let task = disconnectTask {
                await task.value
                if disconnectTask == task { disconnectTask = nil }
            } else {
                return
            }
        }
    }

    /// Reconnect to the same server and keep the workspace: subscriptions,
    /// monitored items (mode, filter, sampling) and the event monitor are
    /// re-created on the new session. While the automatic reconnect is
    /// waiting, this only makes it try at once.
    func reconnect() async {
        if opcuaService.hasClient && !isConnected {
            opcuaService.retryReconnectNow()
            return
        }
        // After a failed manual reconnect of a reverse connection the server
        // must dial in again: listen once more instead of dialing forward to
        // the URL it reported, which the firewall usually blocks.
        guard isConnected || opcuaService.resumesReverseConnect else {
            await connect(to: serverUrl)
            return
        }
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        connectTask?.cancel()
        await drainLifecycleTasks()
        guard generation == lifecycleGeneration else { return }

        let task = Task {
            isLoading = true
            defer { isLoading = false }
            // A failure text of an earlier attempt must not outlive this one.
            connectionVM.resetConnectFailure()
            do {
                try await opcuaService.reconnectPreservingSubscriptions()
                connectionVM.clearBrowseState()
                await loadRootNodes()
            } catch is CancellationError {
                return
            } catch {
                connectionVM.clearBrowseState()
                connectionVM.recordConnectFailure(error, url: serverUrl)
            }
        }
        connectTask = task
        await task.value
        if connectTask == task { connectTask = nil }
    }

    /// Skips the wait of the automatic reconnect.
    func retryReconnectNow() {
        opcuaService.retryReconnectNow()
    }

    // NodeSet Facade
    // File-menu hooks operate on the shared `nodeSetEditorVM` instance so the
    // editor window and the menu commands stay in sync.

    /// File ▸ New. False when the user cancelled the discard prompt; the
    /// caller then stays where it is (no toast, no tab switch).
    @discardableResult
    func createNewNodeSet() -> Bool {
        guard nodeSetEditorVM.createProject(
            name: "Untitled",
            namespaceUri: "http://example.org/UA/Untitled/",
            version: "1.0.0"
        ) else { return false }
        ToastManager.shared.success(String(localized: "New NodeSet Created"),
                                 message: String(localized: "Start modelling in the Professional Editor."))
        return true
    }

    /// File ▸ Open: the file becomes the Professional Editor's project. False
    /// when the user cancelled the discard prompt or the file failed to load.
    @discardableResult
    func importNodeSet(from url: URL) async -> Bool {
        nodeSetEditorVM.errorMessage = nil
        guard await nodeSetEditorVM.openNodeSet(from: url) else {
            postEditorError(String(localized: "Import Failed"), message: nodeSetEditorVM.errorMessage)
            return false
        }
        let warnings = nodeSetEditorVM.importWarnings
        if let first = warnings.first {
            ToastManager.shared.warning(
                String(localized: "NodeSet imported with warnings"),
                message: String(localized: "\(warnings.count) items in \(url.lastPathComponent) could not be imported. First: \(first)"))
        } else {
            ToastManager.shared.success(String(localized: "NodeSet Imported"),
                                     message: String(format: String(localized: "Loaded %@."), url.lastPathComponent))
        }
        return true
    }

    /// ⌘S: the active document (Professional project, else the selected
    /// classic set) to its file; asks for one the first time. The editor
    /// exports off the main actor and marks the document saved.
    @discardableResult
    func saveNodeSet() async -> Bool {
        await saveActiveNodeSet { pro in await pro.save() } classic: { vm, set in await vm.save(set) }
    }

    /// ⇧⌘S with the editor's own save panel.
    @discardableResult
    func saveNodeSetAs() async -> Bool {
        await saveActiveNodeSet { pro in await pro.saveAs() } classic: { vm, set in await vm.saveAs(set) }
    }

    /// Save As to a URL the caller picked. Goes through the editor, so the
    /// document is bound to `url` and no longer shows as edited. Validation
    /// errors do not block the save; the editor reports them.
    @discardableResult
    func exportNodeSet(to url: URL) async -> Bool {
        await saveActiveNodeSet { pro in await pro.save(to: url) } classic: { vm, set in await vm.save(set, to: url) }
    }

    private func saveActiveNodeSet(
        professional: (ProfessionalNodeSetEditorViewModel) async -> Bool,
        classic: (NodeSetEditorViewModel, EditableNodeSet) async -> Bool
    ) async -> Bool {
        let saved: Bool
        let name: String
        // Validation errors of the written file; the editors warn "Saved
        // with errors" themselves, and a success toast would contradict it.
        let errors: Int
        if nodeSetEditorVM.currentProject != nil {
            nodeSetEditorVM.errorMessage = nil
            saved = await professional(nodeSetEditorVM)
            name = nodeSetEditorVM.documentURL?.lastPathComponent ?? nodeSetEditorVM.documentName
            errors = nodeSetEditorVM.lastSaveErrorCount
            if !saved { postEditorError(String(localized: "Export Failed"), message: nodeSetEditorVM.errorMessage) }
        } else if let set = classicNodeSetVM.selectedNodeSet {
            classicNodeSetVM.errorMessage = nil
            saved = await classic(classicNodeSetVM, set)
            name = classicNodeSetVM.fileURL(of: set)?.lastPathComponent ?? set.name
            errors = classicNodeSetVM.lastSaveErrorCount
            if !saved { postEditorError(String(localized: "Export Failed"), message: classicNodeSetVM.errorMessage) }
        } else {
            postNothingToExport()
            return false
        }
        // A cancelled panel or prompt returns false without an error: no toast.
        if saved, errors == 0 {
            ToastManager.shared.success(String(localized: "NodeSet Saved"),
                                     message: String(format: String(localized: "Saved %@."), name))
        }
        return saved
    }

    /// The editor shows its own alert only in its window; a menu command may
    /// run while that window is closed, so a failure is also a toast.
    private func postEditorError(_ title: String, message: String?) {
        guard let message, !message.isEmpty else { return }
        ToastManager.shared.error(title, message: message)
    }

    private func postNothingToExport() {
        ToastManager.shared.warning(String(localized: "Nothing to Export"),
                                 message: String(localized: "Create or open a NodeSet first."))
    }

    /// Running iCloud save or C++ export (`cancelNodeSetExport`).
    @ObservationIgnored private var nodeSetExportTask: Task<Bool, Never>?

    /// Stops a running iCloud save or C++ export; nothing is written then.
    func cancelNodeSetExport() {
        nodeSetExportTask?.cancel()
    }

    /// Runs `work` as the cancellable export task with the busy overlay.
    private func runNodeSetExport(_ message: String, _ work: @escaping @MainActor () async -> Bool) async -> Bool {
        nodeSetExportTask?.cancel()
        busyMessage = message
        let task = Task { await work() }
        nodeSetExportTask = task
        let result = await task.value
        if nodeSetExportTask == task {
            nodeSetExportTask = nil
            busyMessage = nil
        }
        return result
    }

    /// Save the current NodeSet to iCloud Drive (visible as
    /// "iCloud Drive › iOPCPlayer › NodeSets › <name>.xml").
    @discardableResult
    func saveNodeSetToICloud() async -> Bool {
        guard let editable = activeEditableNodeSet else {
            ToastManager.shared.warning(String(localized: "Nothing to Save"),
                                     message: String(localized: "Open or create a NodeSet first."))
            return false
        }
        let modelName = activeNodeSetName ?? "Untitled"
        let store = CloudNodeSetStore.shared
        // The cached availability may still be cold; resolve once before failing.
        var available = store.isAvailable
        if !available { available = await store.refreshAvailability() }
        guard available else {
            // Honest cause: the app's iCloud container could not be resolved.
            // That happens without the iCloud entitlement (e.g. this build)
            // as well as when iCloud Drive is off or the user is signed out.
            ToastManager.shared.warning(
                String(localized: "iCloud Drive Unavailable"),
                message: String(localized: "This app's iCloud container is not reachable. Either this version doesn't support iCloud, or iCloud Drive is turned off or you aren't signed in to iCloud."))
            return false
        }
        return await runNodeSetExport(String(localized: "Saving to iCloud…")) {
            do {
                // The XML is built off the main actor from a snapshot.
                let result = try await editable.exportInBackground()
                try Task.checkCancellation()
                let url = try await store.save(xml: result.xml, named: modelName.isEmpty ? "Untitled" : modelName)
                let errors = result.warnings.filter { $0.severity == .error }
                if let first = errors.first {
                    ToastManager.shared.warning(
                        String(localized: "Saved to iCloud with errors"),
                        message: String(localized: "\(errors.count) problems were found in \(url.lastPathComponent). First: \(first.message)"))
                } else {
                    ToastManager.shared.success(
                        String(localized: "Saved to iCloud"),
                        message: String(format: String(localized: "Available on all your devices: %@"), url.lastPathComponent))
                }
                return true
            } catch is CancellationError {
                return false
            } catch {
                ToastManager.shared.error(String(localized: "iCloud Save Failed"), message: error.localizedDescription)
                return false
            }
        }
    }

    /// Generates the C++ server bundle off the main actor and writes it with
    /// `CppBundleWriter`: edited method files, main.cpp and CMakeLists.txt
    /// are kept (the new version goes next to them), and so are files of the
    /// same name that iOPCPlayer did not write. Untouched and generated files
    /// are replaced.
    @discardableResult
    func exportCppBundle(to url: URL) async -> Bool {
        guard let editable = activeEditableNodeSet else {
            postNothingToExport()
            return false
        }
        return await runNodeSetExport(String(localized: "Generating C++ server bundle…")) {
            do {
                let bundle = try await editable.generateCppCodeInBackground()
                try Task.checkCancellation()
                let report = try await Self.writeBundle(bundle, to: url)
                let summary = CppBundleWriter.summary(report, folderName: url.lastPathComponent)
                if let first = bundle.warnings.first {
                    // E.g. required-model namespaces the bundle cannot load.
                    ToastManager.shared.warning(
                        String(localized: "C++ Bundle Generated with Warnings"),
                        message: summary + "\n" + String(localized: "\(bundle.warnings.count) warnings. First: \(first)"))
                } else {
                    ToastManager.shared.success(String(localized: "C++ Bundle Generated"), message: summary)
                }
                return true
            } catch is CancellationError {
                return false
            } catch {
                ToastManager.shared.error(String(localized: "C++ Export Failed"), message: error.localizedDescription)
                return false
            }
        }
    }

    /// File writes of exports run off the main actor (large models write megabytes).
    @concurrent
    private nonisolated static func writeBundle(_ bundle: CppCodeGeneratorResult, to url: URL) async throws -> CppBundleWriter.Report {
        try CppBundleWriter.write(bundle, to: url)
    }

    // Sub-VM access for menu commands

    var connectionViewModel: ConnectionViewModel { connectionVM }
    var subscriptionViewModel: SubscriptionViewModel { subscriptionVM }
    var browseViewModel: BrowseViewModel { browseVM }

    // Remote NodeManagement Facade

    struct NodeAddRequest: Identifiable {
        let id = UUID()
        let parent: BrowseTreeNode
        let isVariable: Bool
    }
    /// Set by the browser context menu to present the Add-Node sheet.
    var pendingNodeAdd: NodeAddRequest?

    /// Delete a node on the connected server (see `BrowseViewModel.deleteRemoteNode`:
    /// the parent is reloaded and the node leaves history and favorites).
    func deleteRemoteNode(_ node: BrowseTreeNode) async {
        await browseVM.deleteRemoteNode(node)
    }

    /// Add an Object or Variable under `parent` on the server, then reload
    /// the parent. The BrowseName's namespace is the one of `nodeId` when it
    /// is given, else the parent's. Errors are shown like other failures.
    func addRemoteNode(under parent: BrowseTreeNode, isVariable: Bool,
                       nodeId: String, browseName: String, displayName: String,
                       dataType: String) async {
        let trimmed = nodeId.trimmingCharacters(in: .whitespaces)
        let requested = trimmed.isEmpty ? nil : opcuaService.parseNodeId(trimmed)
        if !trimmed.isEmpty, requested == nil {
            presentError(String(localized: "Invalid NodeId \"\(trimmed)\"."))
            return
        }
        do {
            try await browseVM.addRemoteNode(under: parent, isVariable: isVariable, requestedId: requested,
                                             browseName: browseName,
                                             namespaceIndex: requested?.namespaceIndex ?? parent.nodeId.namespaceIndex,
                                             displayName: displayName, dataType: dataType)
        } catch {
            presentError(error.localizedDescription)
        }
    }

    // Browse Facade

    func loadRootNodes() async { await browseVM.loadRootNodes() }
    func expandNode(_ node: BrowseTreeNode) async { await browseVM.expandNode(node) }
    func selectNode(_ node: BrowseTreeNode) async { await browseVM.selectNode(node) }
    func loadNodeInfo(for node: BrowseTreeNode) async { await browseVM.loadNodeInfo(for: node) }
    func loadNodeReferences(for node: BrowseTreeNode) async { await browseVM.loadNodeReferences(for: node) }
    func goBack() async { await browseVM.goBack() }
    func goForward() async { await browseVM.goForward() }
    func goToHistory(at index: Int) async { await browseVM.goToHistory(at: index) }
    func navigateToNode(_ nodeId: OPCUANodeId) async { await browseVM.navigateToNode(nodeId) }

    // Favorites Facade

    func toggleFavorite(_ node: BrowseTreeNode) { favoritesVM.toggleFavorite(node) }
    func isFavorite(_ node: BrowseTreeNode) -> Bool { favoritesVM.isFavorite(node) }
    func loadFavorites() { favoritesVM.loadFavorites() }
    func clearAllFavorites() { favoritesVM.clearAllFavorites() }

    // Attribute Facade

    func refreshCurrentValue() async { await attributeVM.refreshCurrentValue() }
    /// True when the value was written. `allowResize` lets array input change
    /// the element count of the current array.
    @discardableResult
    func writeValue(_ valueString: String, allowResize: Bool = false) async -> Bool {
        await attributeVM.writeValue(valueString, allowResize: allowResize)
    }

    // Method Facade

    func loadMethodInfo(methodId: OPCUANodeId, objectId: OPCUANodeId) async {
        await methodVM.loadMethodInfo(methodId: methodId, objectId: objectId)
    }

    // Subscription Facade

    /// The default publishing interval comes from Settings ("Subscription
    /// Defaults"), kept within 50 ms … 10 s.
    func createSubscription(publishingInterval: Double = AppSettings.clampedPublishingInterval,
                            lifetimeCount: UInt32 = 10000,
                            maxKeepAliveCount: UInt32 = 10,
                            maxNotificationsPerPublish: UInt32 = 0,
                            priority: UInt8 = 0,
                            publishingEnabled: Bool = true) async {
        await subscriptionVM.createSubscription(
            publishingInterval: publishingInterval,
            lifetimeCount: lifetimeCount,
            maxKeepAliveCount: maxKeepAliveCount,
            maxNotificationsPerPublish: maxNotificationsPerPublish,
            priority: priority,
            publishingEnabled: publishingEnabled)
    }
    func deleteSubscription(_ subscription: OPCUASubscription) async {
        await subscriptionVM.deleteSubscription(subscription)
    }
    func stopMonitoring(_ item: OPCUAMonitoredItem, from subscriptionId: UInt32) async {
        await subscriptionVM.stopMonitoring(item, from: subscriptionId)
    }
    /// Several items at once (one request per subscription).
    func stopMonitoring(_ items: [OPCUAMonitoredItem]) async {
        await subscriptionVM.stopMonitoring(items)
    }
    func clearDataChanges() { subscriptionVM.clearDataChanges() }
    func clearEvents() { subscriptionVM.clearEvents() }

    /// Enable/disable publishing on every subscription. On a failure the ones
    /// already switched are switched back (best effort), the error is shown
    /// as a toast and false is returned, so callers can roll back UI state
    /// such as the Subscription menu's pause flag.
    @discardableResult
    func setPublishingMode(enabled: Bool) async -> Bool {
        var switched: [UInt32] = []
        for subscription in opcuaService.subscriptions where subscription.lostReason == nil && subscription.isEnabled != enabled {
            do {
                try await opcuaService.setPublishingMode(subscriptionId: subscription.id, enabled: enabled)
                switched.append(subscription.id)
            } catch {
                for id in switched {
                    try? await opcuaService.setPublishingMode(subscriptionId: id, enabled: !enabled)
                }
                ToastManager.shared.error(String(localized: "toast.publishingModeFailed"),
                                       message: error.localizedDescription)
                return false
            }
        }
        return true
    }

    /// True when every live subscription has publishing turned off.
    var isPublishingPaused: Bool {
        let live = subscriptions.filter { $0.lostReason == nil }
        return !live.isEmpty && live.allSatisfy { !$0.isEnabled }
    }

    // Event (Alarms & Conditions) Facade

    // Pass-throughs to SubscriptionViewModel, which validates comment/duration.

    func acknowledgeEvent(_ event: OPCUAEvent, comment: String) async {
        await subscriptionVM.acknowledge(event, comment: comment, confirm: false)
    }
    func confirmEvent(_ event: OPCUAEvent, comment: String) async {
        await subscriptionVM.confirm(event, comment: comment)
    }
    func addEventComment(_ event: OPCUAEvent, comment: String) async {
        await subscriptionVM.addComment(event, comment: comment)
    }
    func setEventConditionEnabled(_ event: OPCUAEvent, enabled: Bool) async {
        await subscriptionVM.setEnabled(event, enable: enabled)
    }
    /// OneShotShelve until the alarm returns to normal.
    func shelveEventOneShot(_ event: OPCUAEvent) async {
        await subscriptionVM.oneShotShelve(event)
    }
    /// TimedShelve for `duration` milliseconds (> 0).
    func shelveEventTimed(_ event: OPCUAEvent, duration: Double) async {
        await subscriptionVM.timedShelve(event, duration: duration)
    }
    func unshelveEvent(_ event: OPCUAEvent) async {
        await subscriptionVM.unshelve(event)
    }

    // Error Handling

    func presentError(_ message: String) {
        guard isActiveConnection else {
            // Not visible: an alert would only pop up when switching to it.
            // The toast names the server as the sidebar does (alias first).
            ToastManager.shared.error(ServerAliasStore.shared.alias(for: serverUrl) ?? connectionDisplayName,
                                      message: message)
            opcuaService.clearLastError()
            return
        }
        errorMessage = message
        showError = true
    }

    func dismissError() {
        showError = false
        errorMessage = nil
        opcuaService.clearLastError()
    }
}
