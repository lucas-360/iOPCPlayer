//
//  NavigationState.swift
//  OPC_player
//
//  Type-safe navigation state replacing NotificationCenter for menu commands
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import Observation

@Observable
@MainActor
final class NavigationState {
    /// The most recently created instance (the app creates one). Lets the
    /// connection pool reach it before any call passed it explicitly.
    static weak var latest: NavigationState?

    /// Where the kept UI state and the recent lists live: `.standard` in the
    /// app, an isolated suite in tests.
    @ObservationIgnored let defaults: UserDefaults

    init(defaults: UserDefaults = AppSettings.defaults) {
        self.defaults = defaults
        selectedTab = Self.loadSelectedTab(from: defaults)
        showSidebar = Self.loadFlag(Self.sidebarKey, default: true, in: defaults)
        showStatusBar = Self.loadFlag(Self.statusBarKey, default: true, in: defaults)
        showMonitorPanel = defaults.bool(forKey: Self.monitorPanelKey)
        _recentConnections = Self.loadRecentConnections(from: defaults)
        Self.latest = self
    }

    /// Kept across launches (stable key per tab).
    var selectedTab: NavigationTab {
        didSet {
            guard selectedTab != oldValue else { return }
            defaults.set(selectedTab.storageKey, forKey: Self.selectedTabKey)
        }
    }
    var showConnectionSheet = false
    var showAboutSheet = false
    var showDiscoverServers = false
    var showServerInfo = false
    var showGlobalSearch = false
    var showCertificateTrust = false
    var showQuery = false
    var showNewSubscriptionSheet = false
    var publishingPaused = false
    /// Sidebar and status bar visibility, kept across launches.
    var showSidebar: Bool {
        didSet { defaults.set(showSidebar, forKey: Self.sidebarKey) }
    }
    var showStatusBar: Bool {
        didSet { defaults.set(showStatusBar, forKey: Self.statusBarKey) }
    }
    /// The Data Monitor lives in its own window; the main window shows a
    /// placeholder with a button to dock it back.
    var isMonitorPoppedOut = false
    /// Data Monitor side panel in the main window (kept across launches).
    var showMonitorPanel: Bool {
        didSet { defaults.set(showMonitorPanel, forKey: Self.monitorPanelKey) }
    }

    // View state that must survive tab switches (the tab views are recreated).

    /// Node browser multi-selection (BrowseTreeNode ids).
    var browserSelection: Set<UUID> = []
    var browserSearchText = ""
    var browserShowSearchResults = false
    var browserShowOnlyVariables = false
    var browserShowOnlyMethods = false

    /// Data Monitor search text and selected item, shared by the main window
    /// and the separate monitor window.
    var monitorSearchText = ""
    /// All selected items (⌘-click, ⇧-click); `monitorSelectedItemID` is the
    /// one the dashboard chart and scrolling follow.
    var monitorSelection: Set<OPCUAMonitoredItem.ID> = []
    var monitorSelectedItemID: OPCUAMonitoredItem.ID?
    /// Timestamp toggle of this session; nil until changed (Settings default).
    var monitorShowTimestamps: Bool?

    /// Per-connection part of the state, swapped when another server
    /// connection becomes active (node ids mean nothing on another server).
    struct ConnectionSnapshot {
        /// Same as `NavigationState.apply(_:)` for a connection in the background.
        mutating func apply(_ remap: MonitoredItemRemap) {
            monitorSelection = remap.map(monitorSelection)
            monitorSelectedItemID = monitorSelectedItemID.flatMap { remap.map($0) }
        }

        var browserSelection: Set<UUID> = []
        var browserSearchText = ""
        var browserShowSearchResults = false
        var monitorSearchText = ""
        var monitorSelection: Set<OPCUAMonitoredItem.ID> = []
        var monitorSelectedItemID: OPCUAMonitoredItem.ID?
        var publishingPaused = false
    }

    var connectionSnapshot: ConnectionSnapshot {
        ConnectionSnapshot(browserSelection: browserSelection, browserSearchText: browserSearchText,
                           browserShowSearchResults: browserShowSearchResults,
                           monitorSearchText: monitorSearchText, monitorSelection: monitorSelection,
                           monitorSelectedItemID: monitorSelectedItemID, publishingPaused: publishingPaused)
    }

    /// Follows monitored items to their new ids after a restore (selection
    /// and dashboard focus survive a reconnect).
    func apply(_ remap: MonitoredItemRemap) {
        let selection = remap.map(monitorSelection)
        if selection != monitorSelection { monitorSelection = selection }
        let focused = monitorSelectedItemID.flatMap { remap.map($0) }
        if focused != monitorSelectedItemID { monitorSelectedItemID = focused }
    }

    func restore(_ snapshot: ConnectionSnapshot) {
        browserSelection = snapshot.browserSelection
        browserSearchText = snapshot.browserSearchText
        browserShowSearchResults = snapshot.browserShowSearchResults
        monitorSearchText = snapshot.monitorSearchText
        monitorSelection = snapshot.monitorSelection
        monitorSelectedItemID = snapshot.monitorSelectedItemID
        publishingPaused = snapshot.publishingPaused
    }

    /// Nodes handed to the History view ("Read Server History…", "Open
    /// History" in the Data Monitor). The History view reads it on appear and
    /// on change, applies it and sets it back to nil (`takeHistoryRequest()`).
    var historyRequest: HistoryRequest?

    /// What the History view should show.
    struct HistoryRequest: Equatable, Identifiable, Sendable {
        enum Source: String, Sendable {
            /// HistoryRead on the connected server.
            case server
            /// The local recording (SQLite history).
            case local
        }

        let id = UUID()
        var nodeIds: [OPCUANodeId]
        /// Shown names, 1:1 with `nodeIds` when known (may be empty).
        var displayNames: [String] = []
        var source: Source = .server
        /// Time range to read; nil keeps the view's current range.
        var range: ClosedRange<Date>?

        static func == (lhs: HistoryRequest, rhs: HistoryRequest) -> Bool { lhs.id == rhs.id }
    }

    /// Hands `request` to the History view and switches to its tab.
    func openHistory(_ request: HistoryRequest) {
        historyRequest = request
        selectedTab = .history
    }

    /// The waiting request, cleared (the History view calls it once applied).
    func takeHistoryRequest() -> HistoryRequest? {
        guard let request = historyRequest else { return nil }
        historyRequest = nil
        return request
    }

    /// Server URL handed from File > Open Recent to the connection dialog. The
    /// dialog adopts it on appear and clears it, so a recent entry never
    /// reconnects with the previous server's auth/security configuration.
    var pendingConnectionURL: String? = nil
    /// Profile the user picked for `pendingConnectionURL` (several profiles
    /// can share a URL); nil takes the server's newest profile.
    var pendingConnectionProfileID: UUID? = nil
    /// The dialog connects by itself when the profile needs no input
    /// (Settings ▸ Connection, connect at launch).
    var pendingAutoConnect = false

    // Sheet presentation

    /// Every sheet driven by a NavigationState flag.
    enum Sheet: CaseIterable {
        case connection
        case discoverServers
        case about
        case serverInfo
        case globalSearch
        case certificateTrust
        case query
        case newSubscription
    }

    /// Present `sheet` and close every other flag-driven sheet, so at most one
    /// is requested at a time. The Bool flags stay the source of truth (and
    /// remain usable as bindings).
    func presentSheet(_ sheet: Sheet) {
        for other in Sheet.allCases where other != sheet {
            setSheet(other, presented: false)
        }
        setSheet(sheet, presented: true)
    }

    /// Hand a recent server URL (and the picked profile) to the connection
    /// dialog and open it.
    func openConnectionDialog(prefilledWith url: String, profileID: UUID? = nil, autoConnect: Bool = false) {
        pendingConnectionURL = url
        pendingConnectionProfileID = profileID
        pendingAutoConnect = autoConnect
        presentSheet(.connection)
    }

    private func setSheet(_ sheet: Sheet, presented: Bool) {
        // Only write on change to avoid redundant observation updates.
        switch sheet {
        case .connection:       if showConnectionSheet != presented { showConnectionSheet = presented }
        case .discoverServers:  if showDiscoverServers != presented { showDiscoverServers = presented }
        case .about:            if showAboutSheet != presented { showAboutSheet = presented }
        case .serverInfo:       if showServerInfo != presented { showServerInfo = presented }
        case .globalSearch:     if showGlobalSearch != presented { showGlobalSearch = presented }
        case .certificateTrust: if showCertificateTrust != presented { showCertificateTrust = presented }
        case .query:            if showQuery != presented { showQuery = presented }
        case .newSubscription:  if showNewSubscriptionSheet != presented { showNewSubscriptionSheet = presented }
        }
    }

    /// Recent connection URLs surfaced in the File menu submenu. Persisted as a
    /// JSON string array in UserDefaults so the list survives app restarts.
    /// Backed manually so every mutation — including `recentConnections.removeAll()`
    /// from the File ▸ Clear Recent menu — writes through to UserDefaults.
    @ObservationIgnored
    private var _recentConnections: [String]

    var recentConnections: [String] {
        get {
            access(keyPath: \.recentConnections)
            return _recentConnections
        }
        set {
            withMutation(keyPath: \.recentConnections) {
                _recentConnections = newValue
                Self.saveRecentConnections(newValue, to: defaults)
            }
        }
    }

    func pushRecent(_ url: String) {
        // Mutate a local copy, then assign once so it is a single tracked
        // mutation and a single persist rather than three.
        var list = _recentConnections
        list.removeAll { $0 == url }
        list.insert(url, at: 0)
        if list.count > 10 {
            list.removeLast(list.count - 10)
        }
        recentConnections = list
    }

    /// File > Open Recent > Clear Menu: clears both recent lists, the menu's
    /// URL list and the connection dialog's "Recent Servers" cards.
    func clearRecentConnections() {
        recentConnections = []
        defaults.removeObject(forKey: Self.recentServersKey)
    }

    /// UserDefaults key of the connection dialog's recent-server cards
    /// (`@AppStorage` in ImprovedConnectionView).
    nonisolated static let recentServersKey = "recentServers"

    // UI state persistence (UserDefaults).

    nonisolated static let selectedTabKey = "nav.selectedTab"
    nonisolated static let sidebarKey = "nav.sidebarVisible"
    nonisolated static let statusBarKey = "nav.statusBarVisible"
    nonisolated static let monitorPanelKey = "monitorPanelVisible"

    /// A missing key means "never changed", not false.
    private static func loadFlag(_ key: String, default value: Bool, in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? value
    }

    private static func loadSelectedTab(from defaults: UserDefaults) -> NavigationTab {
        guard let key = defaults.string(forKey: selectedTabKey) else { return .browser }
        return NavigationTab.allCases.first { $0.storageKey == key } ?? .browser
    }

    // Recent-connection persistence (UserDefaults, JSON [String]).

    nonisolated static let recentConnectionsKey = "iOPCPlayer.recentConnections"

    private static func loadRecentConnections(from defaults: UserDefaults) -> [String] {
        guard let data = defaults.data(forKey: recentConnectionsKey),
              let list = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return list
    }

    private static func saveRecentConnections(_ list: [String], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        defaults.set(data, forKey: recentConnectionsKey)
    }
}

enum NavigationTab: String, CaseIterable, Identifiable {
    case browser = "Node Browser"
    case attributes = "Attributes"
    case subscriptions = "Subscriptions"
    case events = "Events"
    case monitor = "Data Monitor"
    case nodeSet = "NodeSet Import"
    case nodeSetEditor = "NodeSet Editor"
    case professionalEditor = "Professional Editor"
    case simulationServer = "Simulation Server"
    case history = "History"

    var id: String { rawValue }

    /// Localized display name pulled from `Localizable.xcstrings`.
    var localizedTitle: String {
        switch self {
        case .browser:            return String(localized: "tab.browser")
        case .attributes:         return String(localized: "tab.attributes")
        case .subscriptions:      return String(localized: "tab.subscriptions")
        case .events:             return String(localized: "tab.events")
        case .monitor:            return String(localized: "tab.monitor")
        case .nodeSet:            return String(localized: "tab.nodeSet")
        case .nodeSetEditor:      return String(localized: "tab.nodeSetEditor")
        case .professionalEditor: return String(localized: "tab.professionalEditor")
        case .simulationServer:   return String(localized: "tab.simulationServer")
        case .history:            return String(localized: "tab.history")
        }
    }

    var icon: String {
        switch self {
        case .browser: return "folder.fill"
        case .attributes: return "list.bullet.rectangle"
        case .subscriptions: return "bell.fill"
        case .events: return "exclamationmark.triangle.fill"
        case .monitor: return "chart.line.uptrend.xyaxis"
        case .nodeSet: return "doc.badge.plus"
        case .nodeSetEditor: return "doc.text.magnifyingglass"
        case .professionalEditor: return "cube.transparent.fill"
        case .simulationServer: return "server.rack"
        case .history: return "clock.arrow.circlepath"
        }
    }

    var requiresConnection: Bool {
        switch self {
        case .nodeSet, .nodeSetEditor, .professionalEditor, .simulationServer, .history: return false
        default: return true
        }
    }

    /// Stable persistence key (the raw value is display text).
    var storageKey: String {
        switch self {
        case .browser: return "browser"
        case .attributes: return "attributes"
        case .subscriptions: return "subscriptions"
        case .events: return "events"
        case .monitor: return "monitor"
        case .nodeSet: return "nodeSet"
        case .nodeSetEditor: return "nodeSetEditor"
        case .professionalEditor: return "professionalEditor"
        case .simulationServer: return "simulationServer"
        case .history: return "history"
        }
    }
}
