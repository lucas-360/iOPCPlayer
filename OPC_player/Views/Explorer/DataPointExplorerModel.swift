//
//  DataPointExplorerModel.swift
//  OPC_player
//
//  State of the Data Points window: crawl, lazy node details, live values, filters
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import AppKit
import Combine
import Foundation
import Observation

// Row model

/// Access rights from the AccessLevel attribute (bit 0 read, bit 1 write).
nonisolated enum DataPointAccess: Int, Sendable {
    /// Details not read yet.
    case unknown, none, read, write, readWrite
    /// The access level could not be read (shown as "?", not as loading).
    case unreadable

    init(accessLevel: UInt8) {
        switch (accessLevel & 0x01 != 0, accessLevel & 0x02 != 0) {
        case (true, true): self = .readWrite
        case (true, false): self = .read
        case (false, true): self = .write
        case (false, false): self = .none
        }
    }

    var isWritable: Bool { self == .write || self == .readWrite }

    /// Writing is offered: known writable, or unknown (the write sheet reads
    /// the details again before it encodes anything).
    var mayWrite: Bool { isWritable || self == .unknown || self == .unreadable }
}

/// Attributes read once per node.
nonisolated struct DataPointDetails: Sendable, Equatable {
    let dataTypeId: String?
    let valueRank: Int32
    let access: DataPointAccess
    let description: String

    /// Reading the details failed.
    static let unavailable = DataPointDetails(dataTypeId: nil, valueRank: -1, access: .unreadable, description: "")

    var isUnavailable: Bool { dataTypeId == nil && access == .unreadable }
}

extension DataPointDetails {
    /// From one batched read of `DataPointDetails.attributes` (same order).
    init?(attributes values: [OPCUADataValue]) {
        guard values.count == Self.attributes.count else { return nil }
        let dataType: String?
        switch values[0].value.typedValue {
        case .nodeId(let id) where values[0].isGood && id != "i=0": dataType = id
        default: dataType = nil
        }
        let rank = Self.valueRank(from: values[1])
        // This session may do what AccessLevel AND UserAccessLevel allow.
        let level = Self.accessLevel(from: values[2])
        let userLevel = Self.accessLevel(from: values[3])
        let access: DataPointAccess
        switch (level, userLevel) {
        case let (level?, user?): access = DataPointAccess(accessLevel: level & user)
        case let (level?, nil): access = DataPointAccess(accessLevel: level)
        case let (nil, user?): access = DataPointAccess(accessLevel: user)
        case (nil, nil): access = .unreadable
        }
        let description = values[4].isGood ? values[4].value.typedValue.plainText : ""
        self.init(dataTypeId: dataType, valueRank: rank, access: access, description: description)
    }

    /// DataType, ValueRank, AccessLevel, UserAccessLevel, Description. No
    /// Value: the background loader must not pull every array or blob.
    static let attributes: [UInt32] = [14, 15, 17, 18, 5]

    init(_ info: OPCUANodeInfo) {
        let type = info.dataType.flatMap { $0.isNull ? nil : $0.toString() }
        let level = info.hasUserAccessLevel ? info.accessLevel & info.userAccessLevel : info.accessLevel
        self.init(dataTypeId: type, valueRank: info.valueRank,
                  access: DataPointAccess(accessLevel: level), description: info.description)
    }

    /// ValueRank from server data; anything that is no Int32 counts as scalar
    /// (a broken server must never crash the app).
    static func valueRank(from value: OPCUADataValue) -> Int32 {
        guard value.isGood else { return -1 }
        switch value.value.typedValue {
        case .int32(let rank): return rank
        default:
            guard let n = value.value.typedValue.numericValue, n.isFinite,
                  let rank = Int32(exactly: n.rounded(.towardZero)) else { return -1 }
            return rank
        }
    }

    /// AccessLevel (Byte) from server data; only the low bits matter.
    static func accessLevel(from value: OPCUADataValue) -> UInt8? {
        guard value.isGood else { return nil }
        switch value.value.typedValue {
        case .byte(let level): return level
        case .uint32(let level): return UInt8(truncatingIfNeeded: level)
        default:
            guard let n = value.value.typedValue.numericValue, n.isFinite,
                  let level = UInt64(exactly: n.rounded(.towardZero)) else { return nil }
            return UInt8(truncatingIfNeeded: level)
        }
    }
}

/// One variable in the table (snapshot; values are looked up separately).
nonisolated struct DataPointRow: Identifiable, Equatable, Sendable {
    let id: String
    let nodeId: OPCUANodeId
    let name: String
    let path: String
    let groupId: String
    /// nil while the node details are still loading.
    let dataTypeId: String?
    let dataTypeName: String
    let valueRank: Int32
    let access: DataPointAccess
    let isLogged: Bool
    let isCustomType: Bool
    let hasDetails: Bool
    let nameKey: String
    let pathKey: String
    let typeKey: String

    var isArray: Bool { valueRank >= 0 }

    var dragPayload: DraggableNodeInfo {
        DraggableNodeInfo(nodeId: nodeId, displayName: name, nodeClass: .variable)
    }
}

/// Table sort descriptor (precomputed lowercase keys keep 20k-row sorts fast).
nonisolated struct DataPointSort: SortComparator {
    nonisolated enum Key: String, Hashable, Sendable { case name, path, dataType, access, logged }

    var key: Key
    var order: SortOrder = .forward

    func compare(_ lhs: DataPointRow, _ rhs: DataPointRow) -> ComparisonResult {
        var result = primary(lhs, rhs)
        if result == .orderedSame { result = Self.compare(lhs.pathKey, rhs.pathKey) }
        if result == .orderedSame { result = Self.compare(lhs.id, rhs.id) }
        guard order == .reverse else { return result }
        switch result {
        case .orderedAscending: return .orderedDescending
        case .orderedDescending: return .orderedAscending
        case .orderedSame: return .orderedSame
        }
    }

    private func primary(_ lhs: DataPointRow, _ rhs: DataPointRow) -> ComparisonResult {
        switch key {
        case .name: return Self.compare(lhs.nameKey, rhs.nameKey)
        case .path: return .orderedSame
        case .dataType: return Self.compare(lhs.typeKey, rhs.typeKey)
        case .access: return Self.compare(lhs.access.rawValue, rhs.access.rawValue)
        case .logged: return Self.compare(lhs.isLogged ? 0 : 1, rhs.isLogged ? 0 : 1)
        }
    }

    private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : (a == b ? .orderedSame : .orderedDescending)
    }
}

/// Variables sharing a parent object (grouped layout).
nonisolated struct DataPointGroup: Identifiable, Sendable {
    let id: String
    let path: String
    let pathKey: String
    var rows: [DataPointRow]
}

/// Entry of the data type filter.
nonisolated struct DataPointTypeChoice: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let count: Int
    let isCustom: Bool
}

/// Text exports of the tables (⌘C and CSV).
nonisolated enum DataPointExport {
    static let columns = ["Name", "NodeId", "Path", "DataType", "Access", "Value", "Status", "SourceTime"]

    /// Quotes fields with the separator, quotes or line breaks; text a
    /// spreadsheet would run as a formula gets an apostrophe (server data).
    static func field(_ value: String, separator: Character) -> String {
        var text = value
        if let first = text.first, "=+-@\t\r".contains(first), Double(text) == nil {
            text = "'" + text
        }
        let needsQuotes = text.contains { $0 == separator || $0 == "\"" || $0 == "\n" || $0 == "\r" }
        return needsQuotes ? "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : text
    }

    static func line(_ fields: [String], separator: Character) -> String {
        fields.map { field($0, separator: separator) }.joined(separator: String(separator))
    }

    static func accessText(_ access: DataPointAccess) -> String {
        switch access {
        case .unknown, .unreadable: return ""
        case .none: return "-"
        case .read: return "R"
        case .write: return "W"
        case .readWrite: return "RW"
        }
    }

    static func timestamp(_ date: Date?) -> String {
        date.map { $0.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)) } ?? ""
    }
}

/// Filter, sort and group of the table rows, computed off the main actor
/// from a snapshot of the model.
nonisolated enum DataPointRowBuilder {
    /// Precomputed lowercase keys of one variable.
    struct Keys: Sendable {
        let search: String
        let name: String
        let path: String
    }

    struct Input: Sendable {
        let items: [AddressSpaceCrawler.Item]
        let variableIndices: [Int]
        let keys: [String: Keys]
        let details: [String: DataPointDetails]
        let loggedIds: Set<String>
        /// Trimmed, lowercased search text.
        let query: String
        let includeProperties: Bool
        let propertyType: OPCUANodeId
        let dataTypeFilter: String?
        let writableOnly: Bool
        let loggedOnly: Bool
        let customOnly: Bool
        let sortOrder: [DataPointSort]
    }

    struct Output: Sendable {
        let rows: [DataPointRow]
        let rowIds: Set<String>
        let groups: [DataPointGroup]
        /// Rows matching the search/scope filters, before data-type filters.
        let candidates: Int
        /// Candidates whose details are not loaded yet, in crawl order.
        let pending: [String]
        /// Candidates per DataType id.
        let typeCounts: [String: Int]
    }

    struct DetailStatistics: Sendable {
        /// Data points per DataType id (all nodes with loaded details).
        let usage: [String: Int]
        /// Nodes whose details could not be read.
        let failed: Int
    }

    static func isCustomType(_ typeId: String) -> Bool {
        OPCUANodeId.parse(typeId).map { $0.namespaceIndex != 0 } ?? false
    }

    @concurrent
    static func detailStatistics(_ details: [String: DataPointDetails]) async -> DetailStatistics {
        var usage: [String: Int] = [:]
        var failed = 0
        for detail in details.values {
            if let typeId = detail.dataTypeId { usage[typeId, default: 0] += 1 }
            if detail.isUnavailable { failed += 1 }
        }
        return DetailStatistics(usage: usage, failed: failed)
    }

    @concurrent
    static func build(_ input: Input, typeNames: [String: String]) async -> Output {
        rows(input, typeNames: typeNames)
    }

    /// `typeNames` maps DataType ids to display names (ids without a name
    /// are shown as they are).
    static func rows(_ input: Input, typeNames: [String: String]) -> Output {
        let items = input.items
        var result: [DataPointRow] = []
        var pending: [String] = []
        var typeCounts: [String: Int] = [:]
        var customTypes: [String: Bool] = [:]
        var candidates = 0

        for index in input.variableIndices where index < items.count {
            let item = items[index]
            let id = item.id
            if !input.includeProperties, item.typeDefinition == input.propertyType { continue }
            guard let key = input.keys[id] else { continue }
            if !input.query.isEmpty, !key.search.contains(input.query) { continue }
            let logged = input.loggedIds.contains(id)
            if input.loggedOnly, !logged { continue }
            candidates += 1

            let detail = input.details[id]
            if detail == nil { pending.append(id) }
            let typeId = detail?.dataTypeId
            if let typeId { typeCounts[typeId, default: 0] += 1 }
            var isCustom = false
            if let typeId {
                if let known = customTypes[typeId] {
                    isCustom = known
                } else {
                    isCustom = isCustomType(typeId)
                    customTypes[typeId] = isCustom
                }
            }

            if let filter = input.dataTypeFilter, typeId != filter { continue }
            if input.writableOnly, !(detail?.access.isWritable ?? false) { continue }
            if input.customOnly, !isCustom { continue }

            let typeName = typeId.map { typeNames[$0] ?? $0 } ?? ""
            result.append(DataPointRow(
                id: id, nodeId: item.nodeId, name: item.displayName, path: item.path.joined(separator: " › "),
                groupId: item.parentId.toString(), dataTypeId: typeId, dataTypeName: typeName,
                valueRank: detail?.valueRank ?? -1, access: detail?.access ?? .unknown,
                isLogged: logged, isCustomType: isCustom, hasDetails: detail != nil,
                nameKey: key.name, pathKey: key.path, typeKey: typeName.lowercased()))
        }

        result.sort(using: input.sortOrder)
        return Output(rows: result, rowIds: Set(result.lazy.map(\.id)), groups: group(result),
                      candidates: candidates, pending: pending, typeCounts: typeCounts)
    }

    static func group(_ rows: [DataPointRow]) -> [DataPointGroup] {
        var groups: [DataPointGroup] = []
        var index: [String: Int] = [:]
        for row in rows {
            if let i = index[row.groupId] {
                groups[i].rows.append(row)
            } else {
                index[row.groupId] = groups.count
                groups.append(DataPointGroup(id: row.groupId, path: row.path,
                                             pathKey: row.path.lowercased(), rows: [row]))
            }
        }
        return groups.sorted { $0.pathKey < $1.pathKey }
    }
}

// Model

@MainActor
@Observable
final class DataPointExplorerModel {
    enum Layout: String, CaseIterable, Identifiable {
        case table, grouped
        var id: Self { self }
    }

    /// Scan of the connection, shared with the Methods & Programs window.
    let crawler: AddressSpaceCrawler

    // Filters (user changes rebuild on the next tick)
    var searchText = "" { didSet { scheduleSearchRebuild() } }
    /// Properties (EURange, EngineeringUnits, …) are metadata, hidden by default.
    /// The crawler item carries no reference type, so a property is detected by
    /// its type definition PropertyType (i=68): HasProperty targets must be of
    /// that type, which makes this exact without browsing every node again.
    var includeProperties = false {
        didSet {
            setNeedsRebuild(immediate: true)
            Self.defaults.set(includeProperties, forKey: Keys.includeProperties)
        }
    }
    var dataTypeFilter: String? { didSet { setNeedsRebuild(immediate: true) } }
    var writableOnly = false { didSet { setNeedsRebuild(immediate: true) } }
    var loggedOnly = false { didSet { setNeedsRebuild(immediate: true) } }
    var customOnly = false { didSet { setNeedsRebuild(immediate: true) } }
    var sortOrder: [DataPointSort] = [DataPointSort(key: .path)] {
        didSet {
            setNeedsRebuild(immediate: true)
            if let first = sortOrder.first {
                Self.defaults.set(first.key.rawValue, forKey: Keys.sortKey)
                Self.defaults.set(first.order == .reverse, forKey: Keys.sortReverse)
            }
        }
    }
    var layout: Layout = .table { didSet { Self.defaults.set(layout.rawValue, forKey: Keys.layout) } }

    // Live values
    var isLive = false { didSet { updateLiveTask() } }
    var liveInterval: Double = 2 {
        didSet {
            Self.defaults.set(liveInterval, forKey: Keys.liveInterval)
            if isLive { updateLiveTask(restart: true) }
        }
    }

    // Results
    private(set) var rows: [DataPointRow] = []
    /// Bumped by every rebuild (cheap change signal for the views).
    private(set) var rowsRevision = 0
    private(set) var groups: [DataPointGroup] = []
    private(set) var dataTypeChoices: [DataPointTypeChoice] = []
    /// Rows matching the search/scope filters, before data-type filters.
    private(set) var candidateCount = 0
    private(set) var pendingDetailCount = 0
    /// Nodes whose details could not be read.
    private(set) var failedDetailCount = 0
    /// The detail loader stopped after repeated failures.
    private(set) var detailLoadError: String?
    private(set) var details: [String: DataPointDetails] = [:] { didSet { detailsRevision &+= 1 } }
    private(set) var values: [String: OPCUADataValue] = [:]
    private(set) var lastValueRead: Date?
    private(set) var valueReadError: String?
    /// Data points per DataType id (all nodes with loaded details).
    private(set) var typeUsage: [String: Int] = [:]
    /// Variables found by the scan.
    private(set) var variableCount = 0

    // Server type discovery (kept here so it survives pane switches)
    private(set) var isDiscoveringTypes = false
    private(set) var discoveredTypeCount: Int?

    /// Row shown in the write sheet.
    var writeTarget: DataPointRow?

    // Mirrors of OPCUAService state (fed by the view via onReceive)
    private(set) var loggedIds: Set<String> = [] { didSet { sortedLoggedIdsCache = nil } }
    private(set) var isRecording = true
    private(set) var recordOnlyMarked = false
    /// Node ids monitored in any subscription (refreshed when items change,
    /// not on every data batch).
    private(set) var monitoredIds: Set<String> = []
    /// Nodes waiting for their monitored item before they are marked.
    private(set) var pendingLoggingIds: Set<String> = []

    @ObservationIgnored private weak var viewModel: MainViewModel?
    /// Opens the main window's browser at a node (set by the window view).
    @ObservationIgnored var openInBrowser: ((OPCUANodeId) -> Void)?
    private var service: OPCUAService? { viewModel?.opcuaService }
    /// The session is interrupted (reconnect): values on screen are the last
    /// ones read and are shown as stale. Observed through the view model.
    var valuesAreStale: Bool {
        guard let viewModel else { return false }
        return !viewModel.isConnected && ExplorerConnectionContext.phase(of: viewModel) == .reconnecting
    }
    /// Read-only connection: Write stays off (the service refuses it anyway).
    var isReadOnly: Bool { viewModel?.isReadOnly ?? false }
    /// The window was closed (onDisappear); only onAppear reopens it.
    @ObservationIgnored private var windowClosed = false
    /// The scene is in the background; only the scene phase clears it.
    @ObservationIgnored private var sceneHidden = false
    /// Two flags so a scene phase change cannot undo a close, and a reset
    /// (new server) cannot fake one.
    private var liveSuspended: Bool { windowClosed || sceneHidden }
    /// Another pane (Change Log, Server Types) is shown.
    @ObservationIgnored private var tableHidden = false
    @ObservationIgnored private var visibleIds: Set<String> = []
    @ObservationIgnored private var rowIds: Set<String> = []
    @ObservationIgnored private var itemIndex: [String: Int] = [:]
    @ObservationIgnored private var variableIndices: [Int] = []
    @ObservationIgnored private var keys: [String: DataPointRowBuilder.Keys] = [:]
    @ObservationIgnored private var indexedCount = 0
    @ObservationIgnored private var indexedGeneration = -1
    @ObservationIgnored private var typeNames: [String: String] = [:]
    @ObservationIgnored private var requestedTypeNames: Set<String> = []
    @ObservationIgnored private var pendingDetailIds: [String] = []
    @ObservationIgnored private var pendingCursor = 0
    /// Failed batches, split up until the broken nodes are found.
    @ObservationIgnored private var detailRetry: [[(String, OPCUANodeId)]] = []
    @ObservationIgnored private var detailRetryIds: Set<String> = []
    @ObservationIgnored private var detailAttempts: [String: Int] = [:]
    @ObservationIgnored private var valueAttempted: Set<String> = []
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    @ObservationIgnored private var detailLoaderId = 0
    @ObservationIgnored private var liveTask: Task<Void, Never>?
    @ObservationIgnored private var rebuildTask: Task<Void, Never>?
    @ObservationIgnored private var rebuildIsImmediate = false
    @ObservationIgnored private var computeTask: Task<Void, Never>?
    @ObservationIgnored private var rebuildSerial = 0
    @ObservationIgnored private var detailsRevision = 0
    @ObservationIgnored private var loggingTask: Task<Void, Never>?
    @ObservationIgnored private var sortedLoggedIdsCache: [String]?
    @ObservationIgnored private var generation = 0

    private static let propertyType = OPCUANodeId(numericId: 68)
    private static let maxNodesPerCycle = 200
    private static let detailBatchSize = 100
    /// Consecutive failed detail reads before the loader waits for the user.
    private static let maxConsecutiveDetailFailures = 8
    /// Values not read automatically: ByteString, XmlElement, Image and its
    /// subtypes, certificates (can be megabytes each).
    private static let blobTypes: Set<String> = ["i=15", "i=16", "i=30", "i=311", "i=2000", "i=2001", "i=2002", "i=2003"]

    private static let defaults = UserDefaults.standard
    private enum Keys {
        static let layout = "dataPoints.layout"
        static let includeProperties = "dataPoints.includeProperties"
        static let liveInterval = "dataPoints.liveInterval"
        static let sortKey = "dataPoints.sortKey"
        static let sortReverse = "dataPoints.sortReverse"
    }

    init(crawler: AddressSpaceCrawler = AddressSpaceCrawler()) {
        self.crawler = crawler
        // Remembered view settings (didSet does not run in init).
        let defaults = Self.defaults
        if let raw = defaults.string(forKey: Keys.layout), let stored = Layout(rawValue: raw) { layout = stored }
        includeProperties = defaults.bool(forKey: Keys.includeProperties)
        let interval = defaults.double(forKey: Keys.liveInterval)
        if [1.0, 2.0, 5.0].contains(interval) { liveInterval = interval }
        if let raw = defaults.string(forKey: Keys.sortKey), let key = DataPointSort.Key(rawValue: raw) {
            sortOrder = [DataPointSort(key: key, order: defaults.bool(forKey: Keys.sortReverse) ? .reverse : .forward)]
        }
    }

    var totalCount: Int { variableCount }

    /// Filters that can only match once node details are loaded.
    var needsDetailsForFilter: Bool { writableOnly || customOnly || dataTypeFilter != nil }

    /// Number of active filter toggles (shown on the compact Filter menu).
    var activeToggleCount: Int {
        [writableOnly, loggedOnly, customOnly, includeProperties].count { $0 }
    }

    func clearFilters() {
        searchText = ""
        dataTypeFilter = nil
        writableOnly = false
        loggedOnly = false
        customOnly = false
    }

    private var registry: CustomTypeRegistry { service?.typeRegistry ?? CustomTypeRegistry.shared }

    // Lifecycle

    func attach(viewModel: MainViewModel) {
        self.viewModel = viewModel
    }

    /// The window shows this model (again).
    func windowDidAppear() {
        windowClosed = false
        setNeedsRebuild(immediate: true)
        updateLiveTask()
    }

    /// Window closed or another connection shown: stop all server traffic,
    /// keep what was loaded.
    func suspend() {
        windowClosed = true
        stopServerTraffic()
    }

    /// Cancels live and detail reads without touching the window state.
    private func stopServerTraffic() {
        updateLiveTask()
        detailTask?.cancel()
        detailTask = nil
        visibleIds = []
    }

    /// True while live and detail reads are paused by the window or scene.
    var isSuspended: Bool { liveSuspended }

    /// Session dropped: pause reads, keep everything for the reconnect.
    func connectionLost() {
        updateLiveTask()
        detailTask?.cancel()
        detailTask = nil
    }

    /// Session back (same server and namespace table).
    func connectionRestored() {
        updateLiveTask()
        if pendingDetailCount > 0 || !detailRetry.isEmpty { ensureDetailLoader() }
    }

    /// A new scan started: details, values and type names are read again
    /// (a PLC download may have changed data types and access levels).
    func scanRestarted() {
        generation += 1
        detailTask?.cancel()
        detailTask = nil
        details = [:]
        values = [:]
        typeNames = [:]
        requestedTypeNames = []
        detailRetry = []
        detailRetryIds = []
        detailAttempts = [:]
        valueAttempted = []
        failedDetailCount = 0
        detailLoadError = nil
        typeUsage = [:]
        visibleIds = []
        dropIndex()
        setNeedsRebuild(immediate: true)
    }

    /// Another server (or the connection was closed): drop everything.
    func reset() {
        // Stops the old server's reads; an open window keeps loading the new
        // scan. Rows of the old server are dropped before Live reads again.
        rows = []
        rowIds = []
        groups = []
        rowsRevision += 1
        stopServerTraffic()
        scanRestarted()
        lastValueRead = nil
        valueReadError = nil
        isDiscoveringTypes = false
        discoveredTypeCount = nil
        dataTypeFilter = nil
        pendingLoggingIds = []
        loggingTask?.cancel()
        loggingTask = nil
    }

    /// Pause live reads while the window is minimized or hidden.
    func setWindowHidden(_ hidden: Bool) {
        guard sceneHidden != hidden else { return }
        sceneHidden = hidden
        updateLiveTask()
        if liveSuspended {
            detailTask?.cancel()
            detailTask = nil
        } else if pendingDetailCount > 0 || !detailRetry.isEmpty {
            ensureDetailLoader()
        }
    }

    /// Pause live reads while the data points are not on screen.
    func setTableHidden(_ hidden: Bool) {
        guard tableHidden != hidden else { return }
        tableHidden = hidden
        updateLiveTask()
    }

    // Inputs from the view

    func itemsDidChange(finished: Bool = false) {
        setNeedsRebuild(immediate: finished)
    }

    func typeNamesDidChange() {
        setNeedsRebuild(immediate: false)
    }

    func updateLoggedIds(_ ids: Set<String>) {
        guard ids != loggedIds else { return }
        loggedIds = ids
        setNeedsRebuild(immediate: true)
    }

    func updateRecording(_ on: Bool) {
        if isRecording != on { isRecording = on }
    }

    func updateRecordOnlyMarked(_ on: Bool) {
        if recordOnlyMarked != on { recordOnlyMarked = on }
    }

    /// Call when monitored items were added or removed.
    func refreshMonitoredIds() {
        guard let viewModel else { return }
        let ids = viewModel.monitoredNodeIds
        if ids != monitoredIds { monitoredIds = ids }
    }

    func setRecording(_ on: Bool) {
        service?.persistToDatabase = on
    }

    func setRecordOnlyMarked(_ on: Bool) {
        service?.logOnlyMarkedNodes = on
    }

    func rowDidAppear(_ id: String) {
        visibleIds.insert(id)
        if details[id] == nil || (values[id] == nil && !isLive) { ensureDetailLoader() }
    }

    func rowDidDisappear(_ id: String) {
        visibleIds.remove(id)
    }

    // Lookup

    func item(for id: String) -> AddressSpaceCrawler.Item? {
        guard indexedGeneration == crawler.generation, let index = itemIndex[id],
              index < crawler.items.count else { return nil }
        return crawler.items[index]
    }

    func displayName(for id: String) -> String? {
        item(for: id)?.displayName
    }

    func row(for id: String) -> DataPointRow? {
        rows.first { $0.id == id }
    }

    /// The part of a selection that is still listed.
    func filterToRows(_ ids: Set<String>) -> Set<String> {
        ids.intersection(rowIds)
    }

    /// Marked nodes by display name (cached; the Change Log lists them).
    var sortedLoggedIds: [String] {
        if let sortedLoggedIdsCache { return sortedLoggedIdsCache }
        let sorted = loggedIds
            .map { (id: $0, name: displayName(for: $0) ?? $0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map(\.id)
        sortedLoggedIdsCache = sorted
        return sorted
    }

    /// Display name for a DataType id (server types resolved on demand).
    func typeName(for typeId: String) -> String {
        if let name = typeNames[typeId] { return name }
        if let def = registry.definition(for: typeId) { return def.name }
        if let id = OPCUANodeId.parse(typeId), id.namespaceIndex == 0, let numeric = UInt32(id.identifier),
           id.identifierType == .numeric {
            let name = OPCUADataTypeRegistry.typeName(for: numeric)
            if !name.hasPrefix("Unknown(") { return name }
        }
        requestTypeName(typeId)
        return typeId
    }

    // Rebuild

    private func setNeedsRebuild(immediate: Bool) {
        if let task = rebuildTask {
            guard immediate, !rebuildIsImmediate else { return }
            task.cancel()
        }
        rebuildIsImmediate = immediate
        let interval = Self.coalescingInterval(forVariables: variableCount)
        rebuildTask = Task { [weak self] in
            if immediate {
                await Task.yield()
            } else {
                // Background updates (crawl, details) are coalesced.
                try? await Task.sleep(for: interval)
            }
            guard !Task.isCancelled, let self else { return }
            self.rebuildTask = nil
            self.rebuildRows()
        }
    }

    /// Typing in the search field: every keystroke restarts a short wait on
    /// large scans, so only the text the user settles on is filtered.
    private func scheduleSearchRebuild() {
        guard let delay = Self.searchDebounce(forVariables: variableCount) else {
            setNeedsRebuild(immediate: true)
            return
        }
        rebuildTask?.cancel()
        rebuildIsImmediate = true
        rebuildTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.rebuildTask = nil
            self.rebuildRows()
        }
    }

    /// Detail batches arrive every few hundred milliseconds; on large scans
    /// the table is refreshed less often so it stays responsive.
    nonisolated static func coalescingInterval(forVariables count: Int) -> Duration {
        .milliseconds(max(700, count / 100))
    }

    /// No wait for small scans (filtering is instant there).
    nonisolated static func searchDebounce(forVariables count: Int) -> Duration? {
        count > 20_000 ? .milliseconds(250) : nil
    }

    private func dropIndex() {
        itemIndex = [:]
        variableIndices = []
        keys = [:]
        indexedCount = 0
        indexedGeneration = crawler.generation
        variableCount = 0
        sortedLoggedIdsCache = nil
    }

    private func indexItems() {
        let items = crawler.items
        // A new scan (also one started from the Methods window) replaces the items.
        if indexedGeneration != crawler.generation || items.count < indexedCount { dropIndex() }
        guard indexedCount < items.count else { return }
        for index in indexedCount..<items.count {
            let item = items[index]
            guard item.nodeClass == .variable else { continue }
            itemIndex[item.id] = index
            variableIndices.append(index)
            let path = item.pathString
            keys[item.id] = DataPointRowBuilder.Keys(
                search: "\(item.displayName)\n\(item.browseName)\n\(path)\n\(item.id)".lowercased(),
                name: item.displayName.lowercased(),
                path: "\(path) › \(item.displayName)".lowercased())
        }
        indexedCount = items.count
        if variableCount != variableIndices.count { variableCount = variableIndices.count }
        sortedLoggedIdsCache = nil
    }

    /// Filtering, sorting and grouping run off the main actor on a snapshot
    /// (hundreds of thousands of rows on large plant servers); one
    /// computation runs at a time and a newer request replaces a queued one.
    private func rebuildRows() {
        indexItems()
        rebuildSerial += 1
        let serial = rebuildSerial
        let input = DataPointRowBuilder.Input(
            items: crawler.items, variableIndices: variableIndices, keys: keys, details: details,
            loggedIds: loggedIds,
            query: searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            includeProperties: includeProperties, propertyType: Self.propertyType,
            dataTypeFilter: dataTypeFilter, writableOnly: writableOnly, loggedOnly: loggedOnly,
            customOnly: customOnly, sortOrder: sortOrder)
        let snapshot = Snapshot(scan: generation, crawl: indexedGeneration, details: detailsRevision)
        let previous = computeTask
        computeTask = Task { [weak self] in
            await previous?.value
            guard let self, serial == self.rebuildSerial else { return }
            await self.computeRows(input, snapshot: snapshot)
        }
    }

    /// What a computation was based on (results of an earlier scan are dropped).
    private struct Snapshot {
        let scan: Int
        let crawl: Int
        let details: Int
    }

    private func isCurrent(_ snapshot: Snapshot) -> Bool {
        snapshot.scan == generation && snapshot.crawl == crawler.generation
    }

    private func computeRows(_ input: DataPointRowBuilder.Input, snapshot: Snapshot) async {
        let stats = await DataPointRowBuilder.detailStatistics(input.details)
        guard isCurrent(snapshot) else { return discardStale(snapshot) }
        // Type names are resolved here (server types are read on demand).
        var names: [String: String] = [:]
        for typeId in stats.usage.keys { names[typeId] = typeName(for: typeId) }
        if let filter = input.dataTypeFilter { names[filter] = typeName(for: filter) }
        let output = await DataPointRowBuilder.build(input, typeNames: names)
        guard isCurrent(snapshot) else { return discardStale(snapshot) }

        rows = output.rows
        rowsRevision += 1
        rowIds = output.rowIds
        groups = output.groups
        candidateCount = output.candidates

        var choices = output.typeCounts.map { id, count in
            DataPointTypeChoice(id: id, name: names[id] ?? id, count: count,
                                isCustom: DataPointRowBuilder.isCustomType(id))
        }
        if let filter = input.dataTypeFilter, output.typeCounts[filter] == nil {
            choices.append(DataPointTypeChoice(id: filter, name: names[filter] ?? filter, count: 0,
                                               isCustom: DataPointRowBuilder.isCustomType(filter)))
        }
        dataTypeChoices = choices.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        typeUsage = stats.usage
        failedDetailCount = stats.failed

        // Details that arrived during the computation are not pending any more.
        let pending = snapshot.details == detailsRevision
            ? output.pending : output.pending.filter { details[$0] == nil }
        pendingDetailIds = pending
        pendingCursor = 0
        pendingDetailCount = pending.count
        if !pending.isEmpty || !detailRetry.isEmpty { ensureDetailLoader() }
    }

    /// A new scan replaced the items during the computation: a reset already
    /// asked for a rebuild, a scan started elsewhere may not have.
    private func discardStale(_ snapshot: Snapshot) {
        if snapshot.scan == generation { setNeedsRebuild(immediate: false) }
    }

    // Node details (data type, access level)

    private func ensureDetailLoader() {
        guard detailTask == nil, detailLoadError == nil, !liveSuspended,
              let service, service.isConnected else { return }
        let gen = generation
        detailLoaderId += 1
        let loaderId = detailLoaderId
        detailTask = Task { [weak self] in
            await self?.loadDetails(generation: gen)
            if self?.detailLoaderId == loaderId { self?.detailTask = nil }
        }
    }

    private func loadDetails(generation gen: Int) async {
        var consecutiveFailures = 0
        while !Task.isCancelled, gen == generation {
            guard let service, service.isConnected else { return }
            let batch = nextDetailBatch()
            guard !batch.isEmpty else {
                await readVisibleValues(generation: gen)
                return
            }
            var newDetails: [String: DataPointDetails] = [:]
            // One Read request per batch instead of several per node.
            do {
                let rows = try await service.readAttributes(DataPointDetails.attributes, of: batch.map(\.1))
                for ((id, _), row) in zip(batch, rows) {
                    newDetails[id] = DataPointDetails(attributes: row) ?? .unavailable
                }
                consecutiveFailures = 0
            } catch {
                // A batch of an earlier scan or server is dropped, never requeued.
                guard gen == generation else { return }
                guard !Task.isCancelled else {
                    requeue([batch], front: true)
                    return
                }
                // Session lost: the batch waits for the reconnect.
                guard service.isConnected else {
                    requeue([batch], front: true)
                    return
                }
                consecutiveFailures += 1
                if consecutiveFailures >= Self.maxConsecutiveDetailFailures {
                    requeue([batch], front: true)
                    detailLoadError = error.localizedDescription
                    return
                }
                if batch.count > 1 {
                    // Halve the batch until the nodes that break it are found.
                    let middle = batch.count / 2
                    requeue([Array(batch[..<middle]), Array(batch[middle...])], front: true)
                } else if let id = batch.first?.0 {
                    let attempt = (detailAttempts[id] ?? 0) + 1
                    detailAttempts[id] = attempt
                    if attempt >= 3 {
                        newDetails[id] = .unavailable
                    } else {
                        requeue([batch], front: false)
                    }
                }
                try? await Task.sleep(for: .milliseconds(300 * min(consecutiveFailures, 5)))
                guard gen == generation else { return }
                // Cancelled during the backoff: the requeued batches wait; a
                // node that just ran out of attempts is still recorded below.
            }
            guard gen == generation else { return }
            // Details read before a pause (connection lost, window closed)
            // are valid: keep them, they are already behind the cursor.
            mergeDetails(newDetails)
            guard !Task.isCancelled else { return }
            await readVisibleValues(generation: gen)
        }
    }

    private func mergeDetails(_ newDetails: [String: DataPointDetails]) {
        guard !newDetails.isEmpty else { return }
        for id in newDetails.keys { detailRetryIds.remove(id) }
        details.merge(newDetails) { _, new in new }
        pendingDetailCount = max(0, pendingDetailCount - newDetails.count)
        setNeedsRebuild(immediate: false)
    }

    private func requeue(_ batches: [[(String, OPCUANodeId)]], front: Bool) {
        let nonEmpty = batches.filter { !$0.isEmpty }
        for batch in nonEmpty { detailRetryIds.formUnion(batch.map(\.0)) }
        if front {
            detailRetry.insert(contentsOf: nonEmpty, at: 0)
        } else {
            detailRetry.append(contentsOf: nonEmpty)
        }
    }

    /// Retried batches first, then visible rows, then the filtered rows in crawl order.
    private func nextDetailBatch() -> [(String, OPCUANodeId)] {
        while !detailRetry.isEmpty {
            let batch = detailRetry.removeFirst().filter { details[$0.0] == nil }
            if !batch.isEmpty { return batch }
        }
        var batch: [(String, OPCUANodeId)] = []
        var taken: Set<String> = []
        for id in visibleIds where details[id] == nil && !detailRetryIds.contains(id) && batch.count < Self.detailBatchSize {
            if let item = item(for: id), taken.insert(id).inserted { batch.append((id, item.nodeId)) }
        }
        while batch.count < Self.detailBatchSize, pendingCursor < pendingDetailIds.count {
            let id = pendingDetailIds[pendingCursor]
            pendingCursor += 1
            guard details[id] == nil, !detailRetryIds.contains(id), taken.insert(id).inserted,
                  let item = item(for: id) else { continue }
            batch.append((id, item.nodeId))
        }
        return batch
    }

    /// Visible scalar rows without a value get one read (no arrays or blobs:
    /// those are read on request, with Read Values or Live).
    private func readVisibleValues(generation gen: Int) async {
        guard !isLive, let service, service.isConnected else { return }
        var targets: [(String, OPCUANodeId)] = []
        for id in visibleIds where values[id] == nil && !valueAttempted.contains(id) && targets.count < readLimit {
            guard let detail = details[id], detail.valueRank == -1, let type = detail.dataTypeId,
                  !Self.blobTypes.contains(type), let item = item(for: id) else { continue }
            targets.append((id, item.nodeId))
        }
        guard !targets.isEmpty else { return }
        valueAttempted.formUnion(targets.map(\.0))
        guard let results = try? await service.readValues(of: targets.map(\.1)),
              gen == generation, !Task.isCancelled else { return }
        var merged = values
        for ((id, _), value) in zip(targets, results) where merged[id] == nil { merged[id] = value }
        values = merged
    }

    /// Reads the details of `ids` (or of every failed node) again.
    func reloadDetails(_ ids: Set<String>? = nil) {
        let targets = ids ?? Set(details.filter { $0.value.isUnavailable }.keys)
        for id in targets {
            details[id] = nil
            detailAttempts[id] = nil
            valueAttempted.remove(id)
        }
        detailLoadError = nil
        setNeedsRebuild(immediate: true)
    }

    /// Lets the loader go on after it stopped on repeated failures.
    func retryDetailLoading() {
        detailLoadError = nil
        ensureDetailLoader()
    }

    /// Details for one node, read now if needed.
    func ensureDetails(for row: DataPointRow) async -> DataPointDetails? {
        if let detail = details[row.id], detail.dataTypeId != nil { return detail }
        return try? await refreshDetails(of: row.nodeId)
    }

    /// Fresh DataType, ValueRank and access (the write sheet never encodes
    /// with a type from an earlier scan).
    func refreshDetails(of nodeId: OPCUANodeId) async throws -> DataPointDetails {
        guard let service else { throw OPCUAError.notConnected }
        let info = try await service.readNodeInfo(of: nodeId)
        let detail = DataPointDetails(info)
        let id = nodeId.toString()
        if itemIndex[id] != nil, details[id] != detail {
            details[id] = detail
            setNeedsRebuild(immediate: false)
        }
        return detail
    }

    private func requestTypeName(_ typeId: String) {
        guard let service, requestedTypeNames.insert(typeId).inserted,
              let node = OPCUANodeId.parse(typeId) else { return }
        let gen = generation
        Task { [weak self] in
            // Attribute 4 = DisplayName; also names aliases of builtin types.
            let value = try? await service.readAttribute(4, of: node)
            guard let self, gen == self.generation else { return }
            if case .localizedText(let text)? = value?.value.typedValue, !text.isEmpty {
                self.typeNames[typeId] = text
                self.setNeedsRebuild(immediate: false)
            } else if value == nil {
                // A failed read is asked again later, not remembered as "no name".
                try? await Task.sleep(for: .seconds(10))
                if gen == self.generation { self.requestedTypeNames.remove(typeId) }
            }
        }
    }

    // Server types

    /// Finds and resolves every structure and enumeration the server defines;
    /// `reload` first drops what the registry learned before.
    func identifyServerTypes(reload: Bool = false) {
        guard !isDiscoveringTypes else { return }
        isDiscoveringTypes = true
        let gen = generation
        let registry = registry
        if reload {
            registry.reloadTypes()
            typeNames = [:]
            requestedTypeNames = []
        }
        Task { [weak self] in
            let count = await registry.discoverServerTypes()
            guard let self else { return }
            self.isDiscoveringTypes = false
            guard gen == self.generation else { return }
            self.discoveredTypeCount = count
            self.setNeedsRebuild(immediate: false)
        }
    }

    // Values

    private var readLimit: Int {
        let serverLimit = Int(viewModel?.serverCapabilities.operationLimits.maxNodesPerRead ?? 0)
        return serverLimit > 0 ? min(Self.maxNodesPerCycle, serverLimit) : Self.maxNodesPerCycle
    }

    private func updateLiveTask(restart: Bool = false) {
        let shouldRun = isLive && !liveSuspended && !tableHidden && (service?.isConnected ?? false)
        if !shouldRun || restart {
            liveTask?.cancel()
            liveTask = nil
        }
        guard shouldRun, liveTask == nil else { return }
        liveTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = await self?.readValuesCycle() else { return }
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    /// One live cycle; nil stops the loop.
    private func readValuesCycle() async -> Double? {
        guard let service, service.isConnected else { return nil }
        await readCurrentValues()
        return max(liveInterval, 0.5)
    }

    /// Reads the visible rows (or the first filtered rows), at most one batch.
    func readCurrentValues() async {
        guard let service, service.isConnected else { return }
        let limit = readLimit
        var targets: [(String, OPCUANodeId)] = []
        for id in visibleIds where rowIds.contains(id) && targets.count < limit {
            if let item = item(for: id) { targets.append((id, item.nodeId)) }
        }
        if targets.isEmpty {
            targets = rows.prefix(limit).map { ($0.id, $0.nodeId) }
        }
        guard !targets.isEmpty else { return }
        let gen = generation
        do {
            let results = try await service.readValues(of: targets.map { $0.1 })
            guard gen == generation else { return }
            var merged = values
            for ((id, _), result) in zip(targets, results) { merged[id] = result }
            values = merged
            lastValueRead = Date()
            valueReadError = nil
        } catch {
            guard gen == generation else { return }
            valueReadError = error.localizedDescription
        }
    }

    // Actions

    private struct Target {
        let id: String
        let nodeId: OPCUANodeId
        let name: String
    }

    /// Node ids for a selection; ids outside the crawl are parsed.
    private func targets(_ ids: some Sequence<String>) -> [Target] {
        var result: [Target] = []
        for id in ids {
            if let item = item(for: id) {
                result.append(Target(id: id, nodeId: item.nodeId, name: monitorName(item)))
            } else if let nodeId = OPCUANodeId.parse(id) {
                result.append(Target(id: id, nodeId: nodeId, name: id))
            }
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// "Parent.Child.Name" without the root, like dropped folders in the monitor.
    private func monitorName(_ item: AddressSpaceCrawler.Item) -> String {
        (item.path.dropFirst() + [item.displayName]).joined(separator: ".")
    }

    /// Through MonitorAddCoordinator: confirmation for large sets, progress, cancel.
    func startMonitoring(_ ids: Set<String>) {
        guard let viewModel else { return }
        let requests = targets(ids).map { MonitorRequest(nodeId: $0.nodeId, displayName: $0.name) }
        MonitorAddCoordinator.coordinator(for: viewModel).add(requests: requests, from: .dataPoints, using: viewModel)
    }

    /// Marks nodes for change logging. Nodes that are not monitored yet are
    /// marked once their monitored item exists; a cancelled or failed add
    /// leaves them unmarked.
    func startLogging(_ enabled: Bool, for ids: Set<String>) {
        guard let service, let viewModel else { return }
        let nodes = targets(ids)
        guard !nodes.isEmpty else { return }
        guard enabled else {
            pendingLoggingIds.subtract(nodes.map { $0.nodeId.toString() })
            // One mutation, one publish and one (debounced) save for the whole selection.
            let logged = nodes.filter { loggedIds.contains($0.nodeId.toString()) }.map(\.nodeId)
            if !logged.isEmpty { service.setLogging(false, for: logged) }
            ToastManager.shared.info(String(localized: "Stopped logging \(nodes.count) data points"))
            return
        }
        let monitored = viewModel.monitoredNodeIds
        let ready = nodes.filter { monitored.contains($0.nodeId.toString()) }
        let waiting = nodes.filter { !monitored.contains($0.nodeId.toString()) }
        let toMark = ready.filter { !loggedIds.contains($0.nodeId.toString()) }.map(\.nodeId)
        if !toMark.isEmpty { service.setLogging(true, for: toMark) }
        if !isRecording {
            ToastManager.shared.info(String(localized: "Logging changes of \(nodes.count) data points"),
                                     message: String(localized: "Recording is off, so changes are not stored in the history."))
        }
        guard !waiting.isEmpty else { return }
        // Changes only arrive for monitored nodes.
        pendingLoggingIds.formUnion(waiting.map { $0.nodeId.toString() })
        // This connection's coordinator: the shared router follows whichever
        // connection added last, so another server could end the wait early.
        let coordinator = MonitorAddCoordinator.coordinator(for: viewModel)
        coordinator.add(
            requests: waiting.map { MonitorRequest(nodeId: $0.nodeId, displayName: $0.name) },
            from: .dataPoints, using: viewModel)
        watchPendingLogging(coordinator)
    }

    /// Marks waiting nodes once the add flow has finished.
    private func watchPendingLogging(_ coordinator: MonitorAddCoordinator) {
        guard loggingTask == nil else { return }
        loggingTask = Task { [weak self] in
            // Give the coordinator a turn to start (or refuse).
            try? await Task.sleep(for: .milliseconds(200))
            while !Task.isCancelled, coordinator.phase != .idle {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard !Task.isCancelled, let self else { return }
            self.loggingTask = nil
            self.finishPendingLogging()
        }
    }

    private func finishPendingLogging() {
        guard let service, let viewModel, !pendingLoggingIds.isEmpty else { return }
        let monitored = viewModel.monitoredNodeIds
        refreshMonitoredIds()
        var skipped = 0
        var toMark: [OPCUANodeId] = []
        for id in pendingLoggingIds {
            if monitored.contains(id), let nodeId = OPCUANodeId.parse(id) {
                if !loggedIds.contains(id) { toMark.append(nodeId) }
            } else {
                skipped += 1
            }
        }
        pendingLoggingIds = []
        if !toMark.isEmpty { service.setLogging(true, for: toMark) }
        if skipped > 0 {
            ToastManager.shared.warning(String(localized: "\(skipped) data points were not marked for logging"),
                                        message: String(localized: "They are not monitored, so no changes would arrive."))
        }
    }

    func showInBrowser(_ nodeId: OPCUANodeId) {
        openInBrowser?(nodeId)
    }

    func copyNodeIds(_ ids: Set<String>) {
        let text = targets(ids).map { $0.id }.joined(separator: "\n")
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // Export

    /// Rows as text: tab-separated for the clipboard, CSV for files. Without
    /// `ids` all rows that pass the filters.
    func exportText(ids: Set<String>? = nil, separator: Character) -> String {
        let selected = ids.map { ids in rows.filter { ids.contains($0.id) } } ?? rows
        var lines = [DataPointExport.line(DataPointExport.columns, separator: separator)]
        for row in selected {
            let value = values[row.id]
            let type = row.dataTypeId == nil ? "" : (row.isArray ? "\(row.dataTypeName)[]" : row.dataTypeName)
            lines.append(DataPointExport.line([
                row.name, row.id, row.path, type, DataPointExport.accessText(row.access),
                value.map { $0.value.typedValue.resolved.displayText } ?? "",
                value.map { $0.status.isGood ? "Good" : $0.status.name } ?? "",
                DataPointExport.timestamp(value?.sourceTimestamp)
            ], separator: separator))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// ⌘C: selected rows with name, NodeId, type and value.
    func copyRows(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(exportText(ids: ids, separator: "\t"), forType: .string)
    }

    // Write

    func write(_ variant: OPCUAVariant, to row: DataPointRow) async throws {
        try await write(variant, to: row.nodeId)
    }

    /// Current value from the server, or nil (no cached fallback).
    func readValue(of row: DataPointRow) async -> OPCUADataValue? {
        try? await readCurrentValue(of: row.nodeId)
    }

    /// Current value from the server; throws instead of falling back to a cached one.
    func readCurrentValue(of nodeId: OPCUANodeId) async throws -> OPCUADataValue {
        guard let service else { throw OPCUAError.notConnected }
        let value = try await service.readValue(of: nodeId)
        let id = nodeId.toString()
        if itemIndex[id] != nil { values[id] = value }
        return value
    }
}

// Write sheet source

/// What the write sheet needs; the Data Points model and a bare service both work.
@MainActor
protocol NodeWriteSource: AnyObject {
    var typeRegistry: CustomTypeRegistry { get }
    func typeName(for typeId: String) -> String
    func refreshDetails(of nodeId: OPCUANodeId) async throws -> DataPointDetails
    func readCurrentValue(of nodeId: OPCUANodeId) async throws -> OPCUADataValue
    func write(_ variant: OPCUAVariant, to nodeId: OPCUANodeId) async throws
    /// Read-only connection: the sheet keeps Write off and says why.
    var isReadOnly: Bool { get }
}

extension NodeWriteSource {
    var isReadOnly: Bool { false }
}

extension DataPointExplorerModel: NodeWriteSource {
    var typeRegistry: CustomTypeRegistry { registry }

    func write(_ variant: OPCUAVariant, to nodeId: OPCUANodeId) async throws {
        guard let service else { throw OPCUAError.notConnected }
        try await service.writeValue(variant, to: nodeId)
        _ = try? await readCurrentValue(of: nodeId)
    }
}

/// Write source for any node of a connection (Data Monitor, browser).
@MainActor
@Observable
final class ServiceNodeWriteSource: NodeWriteSource {
    @ObservationIgnored private let service: OPCUAService
    @ObservationIgnored private var readOnlyBinding: AnyCancellable?

    /// Observable mirror of `OPCUAService.isReadOnly` (a Combine property), so
    /// an open sheet turns Write off as soon as read-only is switched on.
    private(set) var isReadOnly: Bool

    init(service: OPCUAService) {
        self.service = service
        isReadOnly = service.isReadOnly
        readOnlyBinding = service.$isReadOnly
            .removeDuplicates()
            .sink { [weak self] value in
                guard let self, self.isReadOnly != value else { return }
                self.isReadOnly = value
            }
    }

    var typeRegistry: CustomTypeRegistry { service.typeRegistry }

    func typeName(for typeId: String) -> String {
        if let def = service.typeRegistry.definition(for: typeId) { return def.name }
        if let id = OPCUANodeId.parse(typeId), let name = OPCUADataTypeRegistry.typeName(for: id) { return name }
        return typeId
    }

    func refreshDetails(of nodeId: OPCUANodeId) async throws -> DataPointDetails {
        DataPointDetails(try await service.readNodeInfo(of: nodeId))
    }

    func readCurrentValue(of nodeId: OPCUANodeId) async throws -> OPCUADataValue {
        try await service.readValue(of: nodeId)
    }

    func write(_ variant: OPCUAVariant, to nodeId: OPCUANodeId) async throws {
        try await service.writeValue(variant, to: nodeId)
    }
}
