//
//  Workspace.swift
//  OPC_player
//
//  A saved workspace: per server the connection settings (never a
//  password), subscriptions, monitored items, the event monitor and the
//  nodes marked for logging. Node ids are stored with their namespace URI,
//  so a server that reorders its namespace table still gets the right nodes.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import UniformTypeIdentifiers

/// File format constants of `.iopcworkspace` files (JSON).
nonisolated enum WorkspaceFormat {
    static let fileExtension = "iopcworkspace"
    static let typeIdentifier = "com.opcplayer.workspace"
    /// Marker in every file, so a random JSON file is not taken for a workspace.
    static let marker = "iOPCPlayer workspace"
    /// Bumped on incompatible changes; older versions are always readable.
    static let currentVersion = 1

    /// The workspace type, exported in Info.plist (Finder double-click opens it).
    static var contentType: UTType {
        UTType(exportedAs: typeIdentifier, conformingTo: .json)
    }
}

/// Why a workspace file could not be read.
nonisolated enum WorkspaceError: Error, LocalizedError, Equatable {
    case notAWorkspace
    case newerVersion(Int)
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .notAWorkspace:
            return String(localized: "The file is not an iOPCPlayer workspace.")
        case .newerVersion(let version):
            return String(localized: "The workspace was saved by a newer iOPCPlayer (format \(version)). Update the app to open it.")
        case .unreadable(let reason):
            return String(localized: "The workspace could not be read: \(reason)")
        }
    }
}

// Document

/// All servers of a workspace file (File > Save Workspace…) or of the last
/// session; the automatic per-server workspace holds one server.
nonisolated struct WorkspaceDocument: Codable, Sendable, Equatable {
    var format = WorkspaceFormat.marker
    var version = WorkspaceFormat.currentVersion
    var savedAt: Date
    var servers: [WorkspaceServer]

    init(servers: [WorkspaceServer], savedAt: Date = .now) {
        self.servers = servers
        self.savedAt = savedAt
    }

    private enum CodingKeys: String, CodingKey { case format, version, savedAt, servers }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decodeIfPresent(String.self, forKey: .format) ?? ""
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 0
        savedAt = try c.decodeIfPresent(Date.self, forKey: .savedAt) ?? .distantPast
        servers = try c.decodeIfPresent([WorkspaceServer].self, forKey: .servers) ?? []
    }

    /// Monitored items plus event monitors of all servers.
    var itemCount: Int { servers.reduce(0) { $0 + $1.itemCount } }

    /// ISO 8601 with milliseconds; plain ISO 8601 is read as well.
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date))
        }
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) { return date }
            if let date = try? Date.ISO8601FormatStyle().parse(text) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ISO 8601 date: \(text)")
        }
        return decoder
    }

    func encoded() throws -> Data {
        try Self.makeEncoder().encode(self)
    }

    /// Checks marker and version before the content: a newer format is
    /// refused instead of being half understood.
    static func decode(_ data: Data) throws(WorkspaceError) -> WorkspaceDocument {
        struct Header: Decodable {
            var format: String?
            var version: Int?
        }
        let decoder = makeDecoder()
        guard let header = try? decoder.decode(Header.self, from: data),
              header.format == WorkspaceFormat.marker, let version = header.version, version >= 1 else {
            throw .notAWorkspace
        }
        guard version <= WorkspaceFormat.currentVersion else { throw .newerVersion(version) }
        do {
            return try decoder.decode(WorkspaceDocument.self, from: data)
        } catch {
            throw .unreadable(error.localizedDescription)
        }
    }
}

// Server

/// One server of a workspace.
nonisolated struct WorkspaceServer: Codable, Sendable, Equatable {
    var connection: WorkspaceConnection
    /// The server's namespace table when it was saved; moves namespace
    /// indices inside event field keys ("2:Custom") to the current table.
    var namespaceUris: [String]
    var subscriptions: [WorkspaceSubscription]
    /// Position of the subscription new items go to (the default target).
    var defaultSubscriptionIndex: Int?
    var eventMonitor: WorkspaceEventMonitor?
    /// Nodes marked for change logging (expanded node ids).
    var loggedNodes: [String]
    var savedAt: Date

    init(connection: WorkspaceConnection, namespaceUris: [String] = [], subscriptions: [WorkspaceSubscription] = [],
         defaultSubscriptionIndex: Int? = nil, eventMonitor: WorkspaceEventMonitor? = nil,
         loggedNodes: [String] = [], savedAt: Date = .now) {
        self.connection = connection
        self.namespaceUris = namespaceUris
        self.subscriptions = subscriptions
        self.defaultSubscriptionIndex = defaultSubscriptionIndex
        self.eventMonitor = eventMonitor
        self.loggedNodes = loggedNodes
        self.savedAt = savedAt
    }

    private enum CodingKeys: String, CodingKey {
        case connection, namespaceUris, subscriptions, defaultSubscriptionIndex, eventMonitor, loggedNodes, savedAt
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        connection = try c.decode(WorkspaceConnection.self, forKey: .connection)
        namespaceUris = try c.decodeIfPresent([String].self, forKey: .namespaceUris) ?? []
        subscriptions = try c.decodeIfPresent([WorkspaceSubscription].self, forKey: .subscriptions) ?? []
        defaultSubscriptionIndex = try c.decodeIfPresent(Int.self, forKey: .defaultSubscriptionIndex)
        eventMonitor = try c.decodeIfPresent(WorkspaceEventMonitor.self, forKey: .eventMonitor)
        loggedNodes = try c.decodeIfPresent([String].self, forKey: .loggedNodes) ?? []
        savedAt = try c.decodeIfPresent(Date.self, forKey: .savedAt) ?? .distantPast
    }

    var monitoredItemCount: Int { subscriptions.reduce(0) { $0 + $1.items.count } }

    /// Monitored items plus the event monitor (what the restore offer counts).
    var itemCount: Int { monitoredItemCount + (eventMonitor == nil ? 0 : 1) }

    /// Nothing worth restoring.
    var isEmpty: Bool { itemCount == 0 && loggedNodes.isEmpty }

    /// Normalized endpoint URL (the key of the automatic workspace).
    var key: String { connection.key }
}

/// Connection settings of a workspace server. Passwords are never part of
/// it: they stay in the Keychain (connection profiles) or are asked for.
nonisolated struct WorkspaceConnection: Codable, Sendable, Equatable {
    enum SecurityMode: String, Codable, Sendable { case none, sign, signAndEncrypt }
    enum Authentication: String, Codable, Sendable { case anonymous, userPassword, certificate }

    var url: String
    var securityMode: SecurityMode?
    var securityPolicyUri: String?
    var authentication: Authentication
    var username: String?
    var readOnly: Bool
    /// Name the user gave the server (ServerAliasStore).
    var alias: String?
    /// The server dials in (reverse connect): only the dialog can set that up.
    var reverseConnect = false

    init(url: String, securityMode: SecurityMode? = nil, securityPolicyUri: String? = nil,
         authentication: Authentication = .anonymous, username: String? = nil, readOnly: Bool = false,
         alias: String? = nil) {
        self.url = url
        self.securityMode = securityMode
        self.securityPolicyUri = securityPolicyUri
        self.authentication = authentication
        self.username = username
        self.readOnly = readOnly
        self.alias = alias
    }

    private enum CodingKeys: String, CodingKey {
        case url, securityMode, securityPolicyUri, authentication, username, readOnly, alias, reverseConnect
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = try c.decode(String.self, forKey: .url)
        // Unknown values (a newer app) fall back to "ask in the dialog".
        securityMode = (try? c.decodeIfPresent(SecurityMode.self, forKey: .securityMode)) ?? nil
        securityPolicyUri = try c.decodeIfPresent(String.self, forKey: .securityPolicyUri)
        authentication = (try? c.decodeIfPresent(Authentication.self, forKey: .authentication)) ?? .anonymous
        username = try c.decodeIfPresent(String.self, forKey: .username)
        readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
        alias = try c.decodeIfPresent(String.self, forKey: .alias)
        reverseConnect = try c.decodeIfPresent(Bool.self, forKey: .reverseConnect) ?? false
    }

    var key: String { ConnectionProfile.normalizedURL(url) }

    /// No server certificate to trust and no credentials to ask for: such a
    /// server can be connected without the connection dialog.
    var connectsWithoutDialog: Bool {
        securityMode == SecurityMode.none && authentication == .anonymous && !reverseConnect
    }
}

/// A subscription with its requested parameters and items.
nonisolated struct WorkspaceSubscription: Codable, Sendable, Equatable {
    var publishingInterval: Double
    var lifetimeCount: UInt32
    var maxKeepAliveCount: UInt32
    var maxNotificationsPerPublish: UInt32
    var priority: UInt8
    var publishingEnabled: Bool
    var items: [WorkspaceItem]

    init(publishingInterval: Double, lifetimeCount: UInt32 = AppSettings.defaultLifetimeCount,
         maxKeepAliveCount: UInt32 = AppSettings.defaultMaxKeepAliveCount, maxNotificationsPerPublish: UInt32 = 0,
         priority: UInt8 = 0, publishingEnabled: Bool = true, items: [WorkspaceItem] = []) {
        self.publishingInterval = publishingInterval
        self.lifetimeCount = lifetimeCount
        self.maxKeepAliveCount = maxKeepAliveCount
        self.maxNotificationsPerPublish = maxNotificationsPerPublish
        self.priority = priority
        self.publishingEnabled = publishingEnabled
        self.items = items
    }

    private enum CodingKeys: String, CodingKey {
        case publishingInterval, lifetimeCount, maxKeepAliveCount, maxNotificationsPerPublish, priority
        case publishingEnabled, items
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        publishingInterval = try c.decodeIfPresent(Double.self, forKey: .publishingInterval)
            .flatMap { $0.isFinite && $0 >= 0 ? min($0, OPCUAService.publishingIntervalRange.upperBound) : nil }
            ?? AppSettings.clampedPublishingInterval
        lifetimeCount = try c.decodeIfPresent(UInt32.self, forKey: .lifetimeCount) ?? AppSettings.defaultLifetimeCount
        maxKeepAliveCount = try c.decodeIfPresent(UInt32.self, forKey: .maxKeepAliveCount)
            ?? AppSettings.defaultMaxKeepAliveCount
        maxNotificationsPerPublish = try c.decodeIfPresent(UInt32.self, forKey: .maxNotificationsPerPublish) ?? 0
        priority = try c.decodeIfPresent(UInt8.self, forKey: .priority) ?? 0
        publishingEnabled = try c.decodeIfPresent(Bool.self, forKey: .publishingEnabled) ?? true
        items = try c.decodeIfPresent([WorkspaceItem].self, forKey: .items) ?? []
    }
}

/// One monitored item as the user requested it (not the revised values).
nonisolated struct WorkspaceItem: Codable, Sendable, Equatable {
    enum MonitoringMode: String, Codable, Sendable, CaseIterable {
        case disabled, sampling, reporting
    }

    /// `nsu=<uri>;…` for ns > 0 (namespace URI, not index).
    var nodeId: String
    var displayName: String
    var samplingInterval: Double
    var queueSize: UInt32
    var discardOldest: Bool
    var filter: OPCUADataChangeFilter
    var monitoringMode: MonitoringMode

    init(nodeId: String, displayName: String, samplingInterval: Double, queueSize: UInt32,
         discardOldest: Bool = true, filter: OPCUADataChangeFilter = .default, monitoringMode: MonitoringMode = .reporting) {
        self.nodeId = nodeId
        self.displayName = displayName
        self.samplingInterval = samplingInterval
        self.queueSize = queueSize
        self.discardOldest = discardOldest
        self.filter = filter
        self.monitoringMode = monitoringMode
    }

    private enum CodingKeys: String, CodingKey {
        case nodeId, displayName, samplingInterval, queueSize, discardOldest, filter, monitoringMode
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nodeId = try c.decode(String.self, forKey: .nodeId)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        samplingInterval = try c.decodeIfPresent(Double.self, forKey: .samplingInterval)
            .flatMap { $0.isFinite ? OPCUAService.clamped($0, to: OPCUAService.samplingIntervalRange, fallback: 0) : nil }
            ?? OPCUAService.settingsSamplingInterval
        queueSize = try c.decodeIfPresent(UInt32.self, forKey: .queueSize) ?? OPCUAService.settingsQueueSize
        discardOldest = try c.decodeIfPresent(Bool.self, forKey: .discardOldest) ?? true
        filter = (try? c.decodeIfPresent(OPCUADataChangeFilter.self, forKey: .filter)) ?? .default
        monitoringMode = (try? c.decodeIfPresent(MonitoringMode.self, forKey: .monitoringMode)) ?? .reporting
    }
}

extension WorkspaceItem.MonitoringMode {
    nonisolated init(_ mode: OPCMonitoringMode) {
        switch mode {
        case .disabled: self = .disabled
        case .sampling: self = .sampling
        default: self = .reporting
        }
    }

    nonisolated var opcMode: OPCMonitoringMode {
        switch self {
        case .disabled: return .disabled
        case .sampling: return .sampling
        case .reporting: return .reporting
        }
    }
}

/// The event monitor's server-side settings (EventMonitorConfig).
nonisolated struct WorkspaceEventMonitor: Codable, Sendable, Equatable {
    var notifier: String
    var notifierName: String
    var eventType: String
    var eventTypeName: String
    /// Field keys; namespace prefixes refer to `WorkspaceServer.namespaceUris`.
    var fields: [String]
    var severityFilterEnabled: Bool
    var severityOperator: Int32
    var severityThreshold: String
}

// Resolving node ids

/// Something of a workspace that could not be applied.
nonisolated struct WorkspaceIssue: Sendable, Equatable {
    enum Reason: Sendable, Equatable {
        /// The server has no namespace with this URI.
        case unknownNamespace(String)
        /// The text is no valid NodeId.
        case invalidNodeId
        /// The server refused it (status text).
        case rejected(String)
    }

    var name: String
    var nodeId: String
    var reason: Reason

    var message: String {
        let subject = name.isEmpty ? nodeId : name
        switch reason {
        case .unknownNamespace(let uri):
            return String(localized: "\(subject): namespace \(uri) is unknown on this server")
        case .invalidNodeId:
            return String(localized: "\(subject): \(nodeId) is no valid NodeId")
        case .rejected(let status):
            return String(localized: "\(subject): \(status)")
        }
    }
}

/// Node id text <-> node id of the current session, by namespace URI.
nonisolated enum WorkspaceNodeResolver {
    static let standardNamespace = "http://opcfoundation.org/UA/"

    enum Resolution: Sendable, Equatable {
        case resolved(OPCUANodeId)
        case unknownNamespace(String)
        case invalid
    }

    /// `nsu=` is looked up in `namespaces` (an unknown URI is reported, never
    /// mapped to ns=0); `ns=` and plain ids are taken as they are.
    static func resolve(_ text: String, namespaces: [String]) -> Resolution {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let uri = namespaceUri(in: trimmed) {
            var table = namespaces
            // The standard namespace is always index 0, also before the table is known.
            if table.isEmpty { table = [standardNamespace] }
            guard table.contains(uri) else { return .unknownNamespace(uri) }
            return OPCUANodeId.parse(trimmed, namespaces: table).map(Resolution.resolved) ?? .invalid
        }
        return OPCUANodeId.parse(trimmed).map(Resolution.resolved) ?? .invalid
    }

    /// The URI of an `nsu=` id (percent escapes removed), else nil.
    static func namespaceUri(in text: String) -> String? {
        var rest = Substring(text)
        if rest.hasPrefix("svr="), let semi = rest.firstIndex(of: ";") {
            rest = rest[rest.index(after: semi)...]
        }
        guard rest.hasPrefix("nsu="), let semi = rest.firstIndex(of: ";") else { return nil }
        return String(rest[rest.index(rest.startIndex, offsetBy: 4)..<semi]).removingPercentEncoding
    }

    /// Stable text form: `nsu=<uri>;…` when the namespace is known. A node
    /// whose namespace is gone from the server keeps its last known URI.
    static func text(for nodeId: OPCUANodeId, namespaces: [String], missingUri: String? = nil) -> String {
        if let missingUri, nodeId.namespaceIndex > 0 {
            var table = Array(repeating: "", count: Int(nodeId.namespaceIndex) + 1)
            table[Int(nodeId.namespaceIndex)] = missingUri
            return nodeId.expandedString(namespaces: table)
        }
        return nodeId.expandedString(namespaces: namespaces)
    }
}

// Apply plan

/// The event monitor with node ids of the current session.
nonisolated struct WorkspaceResolvedEventMonitor: Sendable, Equatable {
    var notifier: OPCUANodeId
    var notifierName: String
    var eventType: OPCUANodeId
    var eventTypeName: String
    var fields: Set<String>
    var severityFilterEnabled: Bool
    var severityOperator: Int32
    var severityThreshold: String
}

/// A workspace server resolved against the server's current namespace
/// table: what to create, and what can't be (reported per item).
nonisolated struct WorkspaceApplyPlan: Sendable {
    struct Subscription: Sendable {
        var settings: WorkspaceSubscription
        var requests: [MonitoredItemRequest]
        var isDefault: Bool
    }

    var subscriptions: [Subscription] = []
    var eventMonitor: WorkspaceResolvedEventMonitor?
    var loggedNodes: [OPCUANodeId] = []
    var issues: [WorkspaceIssue] = []
    /// Items left out because the connection monitors the node already.
    var skippedCount = 0

    var requestCount: Int { subscriptions.reduce(0) { $0 + $1.requests.count } }

    /// `alreadyMonitored` holds `OPCUANodeId.toString()` keys of the
    /// connection's current items; those are not created twice. With
    /// `keepsEmptySubscriptions`, subscriptions without items are created too
    /// (a fresh restore); otherwise only ones that get items.
    static func make(from server: WorkspaceServer, namespaces: [String], alreadyMonitored: Set<String> = [],
                     keepsEmptySubscriptions: Bool = true) -> WorkspaceApplyPlan {
        var plan = WorkspaceApplyPlan()
        for (index, subscription) in server.subscriptions.enumerated() {
            var requests: [MonitoredItemRequest] = []
            // A node in two subscriptions of the workspace (two rates) is
            // created in both; one already live on the connection, or twice
            // in the same subscription, is not.
            var addedHere: Set<String> = []
            for item in subscription.items {
                switch WorkspaceNodeResolver.resolve(item.nodeId, namespaces: namespaces) {
                case .resolved(let nodeId):
                    let key = nodeId.toString()
                    if alreadyMonitored.contains(key) || addedHere.contains(key) {
                        plan.skippedCount += 1
                        continue
                    }
                    addedHere.insert(key)
                    requests.append(MonitoredItemRequest(
                        nodeId: nodeId, displayName: item.displayName.isEmpty ? key : item.displayName,
                        samplingInterval: max(item.samplingInterval, 0), queueSize: max(item.queueSize, 1),
                        discardOldest: item.discardOldest, filter: item.filter, mode: item.monitoringMode.opcMode))
                case .unknownNamespace(let uri):
                    plan.issues.append(WorkspaceIssue(name: item.displayName, nodeId: item.nodeId,
                                                      reason: .unknownNamespace(uri)))
                case .invalid:
                    plan.issues.append(WorkspaceIssue(name: item.displayName, nodeId: item.nodeId, reason: .invalidNodeId))
                }
            }
            let isDefault = server.defaultSubscriptionIndex == index
            if !requests.isEmpty || (keepsEmptySubscriptions && subscription.items.isEmpty) {
                plan.subscriptions.append(Subscription(settings: subscription, requests: requests, isDefault: isDefault))
            }
        }

        let loggedName = String(localized: "Logged node")
        for text in server.loggedNodes {
            switch WorkspaceNodeResolver.resolve(text, namespaces: namespaces) {
            case .resolved(let nodeId):
                plan.loggedNodes.append(nodeId)
            case .unknownNamespace(let uri):
                plan.issues.append(WorkspaceIssue(name: loggedName, nodeId: text, reason: .unknownNamespace(uri)))
            case .invalid:
                plan.issues.append(WorkspaceIssue(name: loggedName, nodeId: text, reason: .invalidNodeId))
            }
        }

        if let monitor = server.eventMonitor {
            plan.eventMonitor = resolve(monitor, saved: server.namespaceUris, current: namespaces, issues: &plan.issues)
        }
        return plan
    }

    private static func resolve(_ monitor: WorkspaceEventMonitor, saved: [String], current: [String],
                                issues: inout [WorkspaceIssue]) -> WorkspaceResolvedEventMonitor? {
        let name = String(localized: "Event monitor")
        func node(_ text: String) -> OPCUANodeId? {
            switch WorkspaceNodeResolver.resolve(text, namespaces: current) {
            case .resolved(let nodeId): return nodeId
            case .unknownNamespace(let uri):
                issues.append(WorkspaceIssue(name: name, nodeId: text, reason: .unknownNamespace(uri)))
            case .invalid:
                issues.append(WorkspaceIssue(name: name, nodeId: text, reason: .invalidNodeId))
            }
            return nil
        }
        guard let notifier = node(monitor.notifier), let eventType = node(monitor.eventType) else { return nil }
        // Field keys carry namespace indices of the saved table.
        var fields: Set<String> = []
        let table = NamespaceRemap.table(old: saved, new: current)
        for key in monitor.fields {
            guard let table else {
                fields.insert(key)
                continue
            }
            if let moved = NamespaceRemap.remapFieldKey(key, with: table) {
                fields.insert(moved)
            } else {
                issues.append(WorkspaceIssue(name: name, nodeId: key, reason: .unknownNamespace(
                    Self.namespaceOfField(key, in: saved) ?? key)))
            }
        }
        return WorkspaceResolvedEventMonitor(
            notifier: notifier, notifierName: monitor.notifierName, eventType: eventType,
            eventTypeName: monitor.eventTypeName, fields: fields, severityFilterEnabled: monitor.severityFilterEnabled,
            severityOperator: monitor.severityOperator, severityThreshold: monitor.severityThreshold)
    }

    /// URI of the first namespaced segment of a field key, for the report.
    private static func namespaceOfField(_ key: String, in table: [String]) -> String? {
        for segment in key.split(separator: "/") {
            guard let colon = segment.firstIndex(of: ":"), let index = Int(segment[..<colon]),
                  index > 0, index < table.count else { continue }
            return table[index]
        }
        return nil
    }
}
