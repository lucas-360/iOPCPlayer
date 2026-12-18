//
//  FavoritesViewModel.swift
//  OPC_player
//
//  Favorite nodes per server, shared by every connection of the app
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Observation

/// One persisted favorite. Encodes the legacy `FavoriteNode` keys too, so
/// older app versions still read the list; the server and namespace URI
/// make it survive other servers and a reordered namespace table.
struct StoredFavorite: Identifiable, Codable, Sendable, Equatable {
    var id: UUID
    /// NodeId with the namespace index of the server it was added on.
    var nodeId: OPCUANodeId
    var displayName: String
    var nodeClass: OPCUANodeClass
    var path: String
    var addedDate: Date
    /// ApplicationUri of the server (endpoint URL when unknown); nil for
    /// entries from versions before 2.0, which were kept for all servers and
    /// stay that way (nothing tells which server they came from).
    var serverKey: String?
    /// Readable server name for menus.
    var serverName: String?
    /// URI of the node's namespace (nil for namespace 0 or when unknown).
    var namespaceUri: String?

    private enum CodingKeys: String, CodingKey {
        case id, nodeId, displayName, nodeClass, path, addedDate, serverKey, serverName, namespaceUri
    }

    init(nodeId: OPCUANodeId, displayName: String, nodeClass: OPCUANodeClass, path: String,
         serverKey: String?, serverName: String?, namespaceUri: String?, addedDate: Date = Date()) {
        self.id = UUID()
        self.nodeId = nodeId
        self.displayName = displayName
        self.nodeClass = nodeClass
        self.path = path
        self.addedDate = addedDate
        self.serverKey = serverKey
        self.serverName = serverName
        self.namespaceUri = namespaceUri
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        nodeId = try container.decode(OPCUANodeId.self, forKey: .nodeId)
        displayName = try container.decode(String.self, forKey: .displayName)
        let classRaw = try container.decodeIfPresent(UInt32.self, forKey: .nodeClass) ?? 0
        nodeClass = OPCUANodeClass(rawValue: classRaw) ?? .unspecified
        path = try container.decodeIfPresent(String.self, forKey: .path) ?? ""
        addedDate = try container.decodeIfPresent(Date.self, forKey: .addedDate) ?? Date()
        serverKey = try container.decodeIfPresent(String.self, forKey: .serverKey)
        serverName = try container.decodeIfPresent(String.self, forKey: .serverName)
        namespaceUri = try container.decodeIfPresent(String.self, forKey: .namespaceUri)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(nodeId, forKey: .nodeId)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(nodeClass.rawValue, forKey: .nodeClass)
        try container.encode(path, forKey: .path)
        try container.encode(addedDate, forKey: .addedDate)
        try container.encodeIfPresent(serverKey, forKey: .serverKey)
        try container.encodeIfPresent(serverName, forKey: .serverName)
        try container.encodeIfPresent(namespaceUri, forKey: .namespaceUri)
    }

    /// NodeId on a server with namespace table `namespaces`: the stored URI
    /// wins over the stored index (the server may have reordered its table).
    func resolvedNodeId(namespaces: [String]) -> OPCUANodeId? {
        guard let uri = namespaceUri else { return nodeId }
        guard let index = namespaces.firstIndex(of: uri), let ns = UInt16(exactly: index) else { return nil }
        return nodeId.withNamespaceIndex(ns)
    }

    /// Legacy model used by the existing menus and tests.
    var favoriteNode: FavoriteNode {
        FavoriteNode(nodeId: nodeId, displayName: displayName, nodeClass: nodeClass, path: path)
    }
}

/// App-wide favorites, shared by every connection (each MainViewModel used
/// to keep and save its own copy, so the last one to save won).
@MainActor
@Observable
final class FavoritesStore {
    static let shared = FavoritesStore(defaults: .standard)

    @ObservationIgnored let defaults: UserDefaults
    private(set) var entries: [StoredFavorite] = []

    /// One store per defaults suite (tests use isolated suites).
    private static var stores: [ObjectIdentifier: FavoritesStore] = [:]

    static func store(for defaults: UserDefaults) -> FavoritesStore {
        if defaults === UserDefaults.standard { return shared }
        if let existing = stores[ObjectIdentifier(defaults)] { return existing }
        let store = FavoritesStore(defaults: defaults)
        stores[ObjectIdentifier(defaults)] = store
        return store
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        reload()
    }

    /// Re-reads the persisted list (the store always writes through, so this
    /// only matters when someone else changed the defaults).
    func reload() {
        guard let data = defaults.data(forKey: FavoritesViewModel.storageKey),
              let decoded = try? JSONDecoder().decode([StoredFavorite].self, from: data) else {
            entries = []
            return
        }
        entries = decoded
    }

    func add(_ favorite: StoredFavorite) {
        entries.append(favorite)
        save()
    }

    func remove(where predicate: (StoredFavorite) -> Bool) {
        let before = entries.count
        entries.removeAll(where: predicate)
        if entries.count != before { save() }
    }

    func replaceAll(_ newEntries: [StoredFavorite]) {
        entries = newEntries
        save()
    }

    /// Stored namespace indexes of `serverKey`'s entries follow the server's
    /// current namespace table (matched by URI), so menus and the legacy
    /// list show the NodeIds that work now.
    func refreshNamespaceIndexes(serverKey: String, namespaces: [String]) {
        var changed = false
        for index in entries.indices where entries[index].serverKey == serverKey {
            guard let resolved = entries[index].resolvedNodeId(namespaces: namespaces),
                  resolved != entries[index].nodeId else { continue }
            entries[index].nodeId = resolved
            changed = true
        }
        if changed { save() }
    }

    func save() {
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: FavoritesViewModel.storageKey)
        }
    }

    /// JSON for File ▸ Export (pretty printed, stable order).
    func exportData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(entries)
    }

    /// Adds entries from an export; duplicates (same server and NodeId) are
    /// skipped. Returns the number of added favorites.
    @discardableResult
    func importData(_ data: Data) throws -> Int {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let imported = try decoder.decode([StoredFavorite].self, from: data)
        var added = 0
        for var favorite in imported where !entries.contains(where: {
            $0.serverKey == favorite.serverKey && $0.nodeId == favorite.nodeId && $0.namespaceUri == favorite.namespaceUri
        }) {
            favorite.id = UUID()
            entries.append(favorite)
            added += 1
        }
        if added > 0 { save() }
        return added
    }
}

@MainActor
final class FavoritesViewModel {
    unowned let main: MainViewModel

    /// UserDefaults key of the persisted favorites.
    static let storageKey = "favoriteNodes"

    /// Persistence store; tests inject an isolated suite so they never touch
    /// the app's real defaults (shared sandbox container with the store app).
    var defaults: UserDefaults = .standard {
        didSet { store = FavoritesStore.store(for: defaults) }
    }

    private(set) var store: FavoritesStore = .shared

    init(main: MainViewModel) {
        self.main = main
    }

    // Server identity

    /// ApplicationUri of the connected server, else its endpoint URL.
    var serverKey: String {
        if let uri = main.serverInfo?.applicationUri, !uri.isEmpty { return uri }
        return main.opcuaService.endpointUrl ?? main.serverUrl
    }

    private var serverName: String {
        main.connectionDisplayName
    }

    /// Favorites of the connected server, plus entries from versions before
    /// 2.0: those were shared by all servers and carry no server, so they are
    /// listed (and opened with their stored NodeId) on every server instead
    /// of being handed to whichever server connects first.
    var favorites: [StoredFavorite] {
        let key = serverKey
        return store.entries.filter { $0.serverKey == key || $0.serverKey == nil }
    }

    /// The part of `favorites` saved for this server, which is what "Clear All
    /// Favorites" removes. Entries from before 2.0 are shared by every server,
    /// so clearing one server must not delete them for the others; they can
    /// still be removed one at a time.
    var clearableFavorites: [StoredFavorite] {
        let key = serverKey
        return store.entries.filter { $0.serverKey == key }
    }

    /// Favorites saved for other servers (shown separately in the menu).
    var otherServerFavorites: [StoredFavorite] {
        let key = serverKey
        return store.entries.filter { $0.serverKey != nil && $0.serverKey != key }
    }

    // Editing

    func toggleFavorite(_ node: BrowseTreeNode) {
        if isFavorite(node) {
            removeFavorite(nodeId: node.nodeId)
            return
        }
        // Entries of this server stored with an outdated namespace index.
        store.refreshNamespaceIndexes(serverKey: serverKey, namespaces: main.namespaceArray)
        let ns = Int(node.nodeId.namespaceIndex)
        let namespaces = main.namespaceArray
        let favorite = StoredFavorite(
            nodeId: node.nodeId,
            displayName: node.displayName,
            nodeClass: node.nodeClass,
            path: node.path.map(\.displayName).joined(separator: " / "),
            serverKey: serverKey,
            serverName: serverName,
            namespaceUri: ns > 0 && ns < namespaces.count ? namespaces[ns] : nil
        )
        store.add(favorite)
        syncMainList()
    }

    /// Matched like opening a favorite: by namespace URI, so a reordered
    /// namespace table neither hides the star nor creates a duplicate.
    func isFavorite(_ node: BrowseTreeNode) -> Bool {
        let namespaces = main.namespaceArray
        return favorites.contains { $0.resolvedNodeId(namespaces: namespaces) == node.nodeId }
    }

    func removeFavorite(nodeId: OPCUANodeId) {
        let key = serverKey
        let namespaces = main.namespaceArray
        store.remove { ($0.serverKey == key || $0.serverKey == nil) && $0.resolvedNodeId(namespaces: namespaces) == nodeId }
        syncMainList()
    }

    func removeFavorite(_ favorite: StoredFavorite) {
        store.remove { $0.id == favorite.id }
        syncMainList()
    }

    /// Remove `clearableFavorites` (this server's own entries) and persist, so
    /// the cleared state survives a relaunch.
    func clearAllFavorites() {
        let key = serverKey
        store.remove { $0.serverKey == key }
        syncMainList()
    }

    func saveFavorites() {
        store.save()
    }

    /// Re-reads the persisted favorites (MainViewModel init).
    func loadFavorites() {
        store.reload()
        syncMainList()
    }

    /// Call when a connection is established (namespace indexes follow the
    /// server's current table).
    func serverDidConnect() {
        store.refreshNamespaceIndexes(serverKey: serverKey, namespaces: main.namespaceArray)
        syncMainList()
    }

    /// NodeId of `favorite` on the connected server (nil when its
    /// namespace doesn't exist there).
    func resolvedNodeId(of favorite: StoredFavorite) -> OPCUANodeId? {
        favorite.resolvedNodeId(namespaces: main.namespaceArray)
    }

    /// `main.favoriteNodes` mirrors this server's favorites for older callers.
    private func syncMainList() {
        main.favoriteNodes = favorites.map(\.favoriteNode)
    }
}
