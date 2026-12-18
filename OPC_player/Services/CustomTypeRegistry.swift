//
//  CustomTypeRegistry.swift
//  OPC_player
//
//  Resolves server-defined structures and enumerations (DataTypeDefinition,
//  falling back to 1.03 binary dictionaries) and decodes/encodes their values
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Combine
import Foundation
import Observation
import os

@MainActor
@Observable
final class CustomTypeRegistry {
    /// Registry of the connection shown in the UI. Every connection owns one
    /// (`OPCUAService.typeRegistry`); the connection pool points `active` at it.
    static var shared: CustomTypeRegistry { active ?? standalone }
    static weak var active: CustomTypeRegistry?
    private static let standalone = CustomTypeRegistry()

    /// Bumped when definitions arrive, so views showing decoded values refresh.
    private(set) var revision = 0

    @ObservationIgnored private weak var service: OPCUAService?
    @ObservationIgnored private var definitions: [String: CustomDataTypeDefinition] = [:]
    @ObservationIgnored private var layouts: [String: ResolvedDataType] = [:]
    @ObservationIgnored private var encodingToDataType: [String: String] = [:]
    /// Types the server doesn't define (permanent for this connection).
    @ObservationIgnored private var unresolvable: Set<String> = []
    /// Types whose lookup hit a transport/session error, with the time of the
    /// failure; retried after `retryDelay` instead of staying raw all session.
    @ObservationIgnored private var transientFailures: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var pending: Set<String> = []
    @ObservationIgnored private var inFlight: [String: Task<LoadOutcome, Never>] = [:]
    @ObservationIgnored private var dictionaries: [String: BinaryDictionary] = [:]
    /// One read + parse per dictionary, shared by all types that need it.
    @ObservationIgnored private var dictionaryTasks: [String: Task<DictionaryOutcome, Never>] = [:]
    @ObservationIgnored private var failedDictionaries: Set<String> = []
    /// `sessionRestored` already handled the coming sessionGeneration bump.
    @ObservationIgnored private var reconnectHandledByService = false
    /// "dictionary#Name" -> real DataType id of top-level dictionary types.
    @ObservationIgnored private var dictionaryTypeIds: [String: String] = [:]
    /// Namespace URI -> DataTypeDictionary node (for imported dictionaries).
    @ObservationIgnored private var namespaceDictionaries: [String: OPCUANodeId]?
    @ObservationIgnored private var discoveryTask: Task<Int, Never>?
    @ObservationIgnored private var discoveryRunning = false
    @ObservationIgnored private var discoveryIncomplete = false
    /// Bumped by reset and every reconnect handling (read by tests).
    @ObservationIgnored private(set) var generation = 0
    /// Nested ExtensionObject decoding/encoding depth (bodies inside bodies).
    @ObservationIgnored private var decodeDepth = 0
    @ObservationIgnored private var encodeDepth = 0
    /// Decoded bodies; cleared when `revision` changes (definitions changed)
    /// or when the entry or byte budget is used up.
    @ObservationIgnored private var decodeCache: [ExtensionObjectValue: StructureValue] = [:]
    @ObservationIgnored private var decodeCacheBytes = 0
    @ObservationIgnored private var decodeCacheRevision = -1
    /// Bodies that failed to decode with the current definitions (not retried per render).
    @ObservationIgnored private var undecodable: Set<ExtensionObjectValue> = []
    @ObservationIgnored private var undecodableBytes = 0
    /// Bodies above `maxCachedBodySize`: only the few most recent are kept, so
    /// a high-rate subscription of large structures can't pile up memory.
    @ObservationIgnored private var recentLargeDecoded: [(body: ExtensionObjectValue, value: StructureValue)] = []
    @ObservationIgnored private var recentLargeUndecodable: [ExtensionObjectValue] = []
    /// Why a body of this encoding didn't decode (shown next to the raw value).
    @ObservationIgnored private var decodeFailures: [String: String] = [:]
    @ObservationIgnored private var revisionBumpScheduled = false
    /// One delayed re-render after transient failures, once their backoff ran out.
    @ObservationIgnored private var retryBumpScheduled = false
    /// Watches the service's reconnects (new session, maybe a restarted server).
    @ObservationIgnored private var sessionObservation: AnyCancellable?
    /// NamespaceArray the cached `ns=N` ids belong to (read on attach and after reconnects).
    @ObservationIgnored private var knownNamespaces: [String]?
    @ObservationIgnored private var codecStorage: StructureCodec?

    @ObservationIgnored private let logger = Logger(subsystem: "com.LucasAapps.iOPCPlayer", category: "types")

    private static let decodeCacheLimit = 2048
    private static let decodeCacheByteBudget = 8 << 20
    private static let maxCachedBodySize = 256 << 10
    private static let recentLargeLimit = 4
    private static let retryDelay: Duration = .seconds(20)

    private enum LoadOutcome {
        case resolved(ResolvedDataType)
        case missing
        case transient
    }

    private enum DictionaryOutcome {
        case loaded(BinaryDictionary)
        case failed(String)
        case transient
    }

    /// A server request failed for a reason that may go away (timeout,
    /// session or connection lost); the lookup is not cached as missing.
    private struct TransientFailure: Error {}

    init() {
        seedWellKnown()
    }

    // Connection lifecycle

    /// Start resolving against a new session (namespace indices are per server).
    func attach(_ service: OPCUAService) {
        reset()
        self.service = service
        // sessionGeneration is bumped after every automatic reconnect.
        sessionObservation = service.$sessionGeneration.dropFirst().sink { [weak self] _ in
            self?.sessionDidReconnect()
        }
        // Baseline read by the registry itself: the service may already hold
        // the new session's NamespaceArray when the reconnect is reported.
        let gen = generation
        Task { [weak self] in
            let namespaces = await Self.readNamespaceArray(from: service)
            guard let self, gen == self.generation, self.service === service,
                  self.knownNamespaces == nil, let namespaces, !namespaces.isEmpty else { return }
            self.knownNamespaces = namespaces
        }
    }

    func reset() {
        generation += 1
        reconnectHandledByService = false
        service = nil
        sessionObservation = nil
        knownNamespaces = nil
        definitions = [:]
        layouts = [:]
        encodingToDataType = [:]
        unresolvable = []
        transientFailures = [:]
        pending = []
        inFlight.values.forEach { $0.cancel() }
        inFlight = [:]
        dictionaries = [:]
        dictionaryTasks.values.forEach { $0.cancel() }
        dictionaryTasks = [:]
        failedDictionaries = []
        dictionaryTypeIds = [:]
        namespaceDictionaries = nil
        discoveryTask?.cancel()
        discoveryTask = nil
        discoveryRunning = false
        discoveryIncomplete = false
        clearDecodeCache()
        decodeFailures = [:]
        seedWellKnown()
        bumpRevisionNow()
    }

    /// After an automatic reconnect: forget failures from the outage so the
    /// types resolve again. A changed NamespaceArray (server restarted with
    /// other indices) invalidates everything keyed by `ns=N`.
    func didReconnect(namespacesChanged: Bool) {
        guard let service else { return }
        if namespacesChanged {
            attach(service)
            return
        }
        generation += 1
        inFlight.values.forEach { $0.cancel() }
        inFlight = [:]
        dictionaryTasks.values.forEach { $0.cancel() }
        dictionaryTasks = [:]
        unresolvable = []
        transientFailures = [:]
        failedDictionaries = []
        pending = []
        discoveryTask?.cancel()
        discoveryTask = nil
        discoveryRunning = false
        discoveryIncomplete = false
        decodeFailures = [:]
        bumpRevisionNow()
    }

    /// Reads the NamespaceArray of the new session and keeps or drops the
    /// cached types accordingly. A failed read or a missing baseline counts
    /// as changed: stale `ns=N` layouts would decode values with another
    /// type's definition.
    /// The service re-read the NamespaceArray of a new session before it
    /// re-created subscriptions: drop what the outage broke (everything when
    /// the table changed). The sessionGeneration bump that follows the
    /// restore is then not handled a second time.
    func sessionRestored(oldNamespaces: [String], newNamespaces: [String]?) {
        guard service != nil else { return }
        let changed = Self.namespacesChanged(from: oldNamespaces, to: newNamespaces)
        didReconnect(namespacesChanged: changed)
        // A changed table re-attached, which reads its own baseline.
        if !changed, let newNamespaces { knownNamespaces = newNamespaces }
        reconnectHandledByService = true
    }

    private func sessionDidReconnect() {
        if reconnectHandledByService {
            reconnectHandledByService = false
            return
        }
        guard let service else { return }
        let gen = generation
        let baseline = knownNamespaces ?? []
        Task { [weak self] in
            let current = await Self.readNamespaceArray(from: service)
            guard let self, gen == self.generation, self.service === service else { return }
            self.didReconnect(namespacesChanged: Self.namespacesChanged(from: baseline, to: current))
            self.knownNamespaces = current
        }
    }

    nonisolated static func namespacesChanged(from old: [String], to new: [String]?) -> Bool {
        guard let new, !old.isEmpty else { return true }
        return old != new
    }

    private static func readNamespaceArray(from service: OPCUAService) async -> [String]? {
        guard let value = try? await service.readValue(of: OPCUANodeId(numericId: 2255)), value.status.isGood,
              case .array(let items) = value.value.typedValue else { return nil }
        return items.map(\.plainText)
    }

    /// Drop everything learned from the server and resolve again ("Reload types").
    func reloadTypes() {
        guard let service else { return }
        attach(service)
    }

    // Lookup

    func definition(for dataTypeId: String) -> CustomDataTypeDefinition? {
        _ = revision
        return definitions[dataTypeId]
    }

    func layout(for dataTypeId: String) -> ResolvedDataType? {
        _ = revision
        return layouts[dataTypeId]
    }

    /// Builtin type of a simple (sub)type, e.g. a custom alias of Double.
    func builtinType(for dataTypeId: String) -> OPCUABuiltinType? {
        guard case .builtin(let type)? = layout(for: dataTypeId) else { return nil }
        return OPCUABuiltinType(rawValue: Int(type))
    }

    /// OptionSet definition (bit names) of a DataType, if it is one.
    func optionSet(for dataTypeId: String) -> CustomDataTypeDefinition? {
        guard let def = definition(for: dataTypeId), def.isOptionSet else { return nil }
        return def
    }

    func typeName(for dataTypeId: String) -> String? {
        if let def = definition(for: dataTypeId) { return def.name }
        if let id = OPCUANodeId.parse(dataTypeId) { return OPCUADataTypeRegistry.typeName(for: id) }
        return nil
    }

    /// Type name of a raw value without decoding its body.
    func typeName(forEncoding encodingId: String) -> String? {
        _ = revision
        return encodingToDataType[encodingId].flatMap { definitions[$0]?.name }
    }

    /// Server-defined types resolved so far (namespace != 0).
    var customTypes: [CustomDataTypeDefinition] {
        _ = revision
        return definitions.values
            .filter { OPCUANodeId.parse($0.dataTypeId).map { $0.namespaceIndex != 0 } ?? false }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Definition to edit a value with: the value's concrete subtype when it
    /// differs from the declared type, so editing never resets it to the
    /// base type's defaults.
    func editingDefinition(declared: CustomDataTypeDefinition, value: VariantValue) -> CustomDataTypeDefinition {
        guard let concrete = value.structureValue?.dataTypeId, concrete != declared.dataTypeId,
              let def = definition(for: concrete), !def.isEnumeration else { return declared }
        return def
    }

    /// Why the last body with this encoding couldn't be decoded, if it failed.
    func decodeFailure(for encodingId: String) -> String? {
        _ = revision
        return decodeFailures[encodingId]
    }

    // Decode / encode

    private var codec: StructureCodec {
        if let codecStorage { return codecStorage }
        let codec = StructureCodec(definition: { [unowned self] in self.definitions[$0] },
                                   layout: { [unowned self] in self.layouts[$0] },
                                   decodeNested: { [unowned self] in self.decode($0) },
                                   encodeNested: { [unowned self] in try self.encodeThrowing($0) })
        codecStorage = codec
        return codec
    }

    /// Text of a value with this server's types; raw form when unknown
    /// (never another connection's registry).
    func describe(_ value: VariantValue) -> String {
        switch value {
        case .extensionObject(let eo):
            return decode(eo)?.description ?? eo.description
        case .array(let items) where items.contains(where: \.isStructured):
            return "[\(items.map(describe).joined(separator: ", "))]"
        default:
            return value.description
        }
    }

    /// `describe` for the history database and exports: DateTime values,
    /// also inside structures and arrays, as ISO 8601 (independent of the
    /// display language); everything else as `describe` renders it.
    func persistDescription(_ value: VariantValue) -> String {
        switch value {
        case .extensionObject(let eo):
            guard let structure = decode(eo) else { return eo.description }
            return persistText(structure)
        case .structure(let structure):
            return persistText(structure)
        case .array(let items) where items.contains(where: \.isStructured):
            return "[\(items.map(persistDescription).joined(separator: ", "))]"
        default:
            return value.persistDescription(describe: describe)
        }
    }

    private func persistText(_ structure: StructureValue) -> String {
        "{" + structure.fields.map { "\($0.name): \(persistDescription($0.value))" }.joined(separator: ", ") + "}"
    }

    /// Decodes a structure whose type is known; otherwise starts resolving
    /// it in the background and returns nil (views refresh via `revision`).
    func decode(_ eo: ExtensionObjectValue) -> StructureValue? {
        // Reading `revision` keeps views subscribed to newly resolved types.
        if decodeCacheRevision != revision {
            clearDecodeCache()
            decodeCacheRevision = revision
        }
        guard !eo.isXML, !isKnownUndecodable(eo) else { return nil }
        if let cached = cachedDecode(eo) { return cached }
        guard let dataTypeId = encodingToDataType[eo.encodingId] else {
            request(encoding: eo.encodingId)
            return nil
        }
        guard let def = definitions[dataTypeId], !def.isEnumeration else {
            request(type: dataTypeId)
            return nil
        }
        guard decodeDepth < 16 else { return nil }
        decodeDepth += 1
        defer { decodeDepth -= 1 }
        do {
            let value = try codec.decode(def, body: eo.body)
            rememberDecoded(eo, value)
            return value
        } catch OPCUABinaryError.unresolvedType(let id) {
            // A field type that can't be resolved (or no session to ask) fails
            // the same way on every render: remember it like any decode error.
            // reset/didReconnect bump `revision`, which clears this again.
            if service == nil || unresolvable.contains(id) {
                noteDecodeFailure(eo.encodingId, dataTypeId: dataTypeId, OPCUABinaryError.unresolvedType(id))
                rememberUndecodable(eo)
            } else {
                request(type: id)
            }
            return nil
        } catch {
            noteDecodeFailure(eo.encodingId, dataTypeId: dataTypeId, error)
            rememberUndecodable(eo)
            return nil
        }
    }

    // Decode cache (bounded by entries and by body bytes)

    private func clearDecodeCache() {
        decodeCache.removeAll(keepingCapacity: true)
        decodeCacheBytes = 0
        undecodable.removeAll()
        undecodableBytes = 0
        recentLargeDecoded.removeAll()
        recentLargeUndecodable.removeAll()
    }

    private func cachedDecode(_ eo: ExtensionObjectValue) -> StructureValue? {
        if eo.body.count > Self.maxCachedBodySize {
            return recentLargeDecoded.last { $0.body == eo }?.value
        }
        return decodeCache[eo]
    }

    private func isKnownUndecodable(_ eo: ExtensionObjectValue) -> Bool {
        eo.body.count > Self.maxCachedBodySize ? recentLargeUndecodable.contains(eo) : undecodable.contains(eo)
    }

    private func rememberDecoded(_ eo: ExtensionObjectValue, _ value: StructureValue) {
        let size = eo.body.count
        if size > Self.maxCachedBodySize {
            recentLargeDecoded.append((eo, value))
            if recentLargeDecoded.count > Self.recentLargeLimit { recentLargeDecoded.removeFirst() }
            return
        }
        if decodeCache.count >= Self.decodeCacheLimit || decodeCacheBytes + size > Self.decodeCacheByteBudget {
            decodeCache.removeAll(keepingCapacity: true)
            decodeCacheBytes = 0
        }
        decodeCache[eo] = value
        decodeCacheBytes += size
    }

    private func rememberUndecodable(_ eo: ExtensionObjectValue) {
        let size = eo.body.count
        if size > Self.maxCachedBodySize {
            recentLargeUndecodable.append(eo)
            if recentLargeUndecodable.count > Self.recentLargeLimit { recentLargeUndecodable.removeFirst() }
            return
        }
        if undecodable.count >= Self.decodeCacheLimit || undecodableBytes + size > Self.decodeCacheByteBudget {
            undecodable.removeAll()
            undecodableBytes = 0
        }
        if undecodable.insert(eo).inserted { undecodableBytes += size }
    }

    /// Body bytes held by the decode caches (for tests).
    var decodeCacheFootprint: Int {
        decodeCacheBytes + undecodableBytes
            + recentLargeDecoded.reduce(0) { $0 + $1.body.body.count }
            + recentLargeUndecodable.reduce(0) { $0 + $1.body.count }
    }

    /// Logs once per encoding; stored outside observation because decode
    /// runs inside view bodies.
    private func noteDecodeFailure(_ encodingId: String, dataTypeId: String, _ error: Error) {
        let message = error.localizedDescription
        guard decodeFailures[encodingId] != message else { return }
        decodeFailures[encodingId] = message
        logger.error("Decoding \(encodingId, privacy: .public) (\(dataTypeId, privacy: .public)) failed: \(message, privacy: .public)")
    }

    func encode(_ value: StructureValue) -> ExtensionObjectValue? {
        try? encodeThrowing(value)
    }

    func encodeThrowing(_ value: StructureValue) throws -> ExtensionObjectValue {
        guard let def = definitions[value.dataTypeId] else {
            throw OPCUABinaryError.unresolvedType(value.dataTypeId)
        }
        guard let encodingId = def.encodingId, encodingId != "i=0" else {
            throw OPCUABinaryError.invalid(String(localized: "\(def.name) has no binary encoding."))
        }
        // Nested ExtensionObjects come back through here; bound the recursion.
        guard encodeDepth < 16 else { throw OPCUABinaryError.invalid("Structure nesting too deep") }
        encodeDepth += 1
        defer { encodeDepth -= 1 }
        return ExtensionObjectValue(encodingId: encodingId, body: try codec.encode(value, as: def))
    }

    /// Value to start a form with: zeros, the first enum entry, nested
    /// structures filled recursively; optional fields empty.
    func defaultValue(for dataTypeId: String, valueRank: Int32 = -1, depth: Int = 0) -> VariantValue {
        if valueRank >= 0 { return .array([]) }
        guard depth < 8, let layout = layouts[dataTypeId] else { return .null }
        switch layout {
        case .builtin(let type):
            return Self.defaultBuiltin(type)
        case .enumeration(let id):
            let first = definitions[id]?.enumFields.first
            return .enumeration(EnumerationValue(value: Int32(clamping: first?.value ?? 0),
                                                 name: first.map { $0.displayName.isEmpty ? $0.name : $0.displayName }))
        case .structure(let id):
            guard let def = definitions[id] else { return .null }
            let fields = def.isUnion ? Array(def.fields.prefix(1)) : def.fields
            return .structure(StructureValue(
                dataTypeId: id, typeName: def.name,
                fields: fields.map { field in
                    if field.isOptional && !def.isUnion { return StructureFieldValue(name: field.name, value: .null) }
                    return defaultField(field, depth: depth)
                }))
        }
    }

    /// Matrix fields with fixed ArrayDimensions start with that many elements.
    private func defaultField(_ field: CustomDataTypeDefinition.Field, depth: Int) -> StructureFieldValue {
        guard field.valueRank > 1 else {
            return StructureFieldValue(name: field.name,
                                       value: defaultValue(for: field.dataTypeId, valueRank: field.valueRank, depth: depth + 1))
        }
        let dims = field.arrayDimensions.compactMap { Int32(exactly: $0) }
        if dims.count == field.matrixRank, dims.allSatisfy({ $0 > 0 }),
           let count = dims.reduce(Optional(1), { acc, d in acc.flatMap { a in
               let (p, o) = a.multipliedReportingOverflow(by: Int(d)); return o ? nil : p } }),
           count <= 10_000 {
            let element = defaultValue(for: field.dataTypeId, depth: depth + 1)
            return StructureFieldValue(name: field.name, value: .array(Array(repeating: element, count: count)),
                                       arrayDimensions: dims)
        }
        return StructureFieldValue(name: field.name, value: .array([]),
                                   arrayDimensions: Array(repeating: 0, count: field.matrixRank))
    }

    static func defaultBuiltin(_ type: UInt8) -> VariantValue {
        switch type {
        case 1: return .boolean(false)
        case 2: return .sbyte(0)
        case 3: return .byte(0)
        case 4: return .int16(0)
        case 5: return .uint16(0)
        case 6: return .int32(0)
        case 7: return .uint32(0)
        case 8: return .int64(0)
        case 9: return .uint64(0)
        case 10: return .float(0)
        case 11: return .double(0)
        case 12, 16: return .string("")
        case 13: return .dateTime(Date())
        case 14: return .guid("00000000-0000-0000-0000-000000000000")
        case 15: return .byteString(Data())
        case 17, 18: return .nodeId("i=0")
        case 19: return .statusCode(0)
        case 20: return .qualifiedName("")
        case 21: return .localizedText("")
        default: return .null
        }
    }

    // Revision

    /// Coalesces bumps: a discovery storing thousands of types triggers one
    /// re-render per ~100 ms instead of one per type.
    private func scheduleRevisionBump() {
        guard !revisionBumpScheduled else { return }
        revisionBumpScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            self?.flushRevision()
        }
    }

    private func flushRevision() {
        guard revisionBumpScheduled else { return }
        bumpRevisionNow()
    }

    private func bumpRevisionNow() {
        revisionBumpScheduled = false
        revision += 1
    }

    // Resolution

    /// Resolve a DataType and every type its fields use.
    @discardableResult
    func prepare(_ dataTypeId: OPCUANodeId) async -> ResolvedDataType? {
        await resolve(dataTypeId.toString())
    }

    @discardableResult
    func resolve(_ dataTypeId: String) async -> ResolvedDataType? {
        let layout = await resolveQuietly(dataTypeId)
        flushRevision()
        return layout
    }

    /// Resolve without publishing; discovery publishes once at the end.
    private func resolveQuietly(_ dataTypeId: String) async -> ResolvedDataType? {
        guard let layout = await fetchLayout(dataTypeId) else { return nil }
        await resolveDependencies(of: layout)
        return layout
    }

    /// Resolve the type behind a raw value so it decodes right away.
    func prepare(_ value: VariantValue) async {
        switch value {
        case .extensionObject(let eo):
            _ = await resolve(encoding: eo.encodingId)
        case .array(let items):
            var seen: Set<String> = []
            for case .extensionObject(let eo) in items where seen.insert(eo.encodingId).inserted {
                _ = await resolve(encoding: eo.encodingId)
            }
        default:
            break
        }
    }

    /// DataType id behind an encoding node (inverse HasEncoding), resolved.
    func resolve(encoding encodingId: String) async -> String? {
        if let dataTypeId = encodingToDataType[encodingId] {
            await resolve(dataTypeId)
            return dataTypeId
        }
        guard let service, let node = OPCUANodeId.parse(encodingId), !isBackingOff(encodingId) else { return nil }
        let gen = generation
        let source: OPCUANodeId?
        do {
            source = try await serverCall {
                try await service.browse(node, referenceType: OPCUANodeId(numericId: 38), direction: .inverse)
            }?.first?.nodeId
        } catch {
            if gen == generation { noteTransient(encodingId) }
            return nil
        }
        guard gen == generation else { return nil }
        guard let source else {
            // Some servers omit HasEncoding references: resolve all server
            // types once and match their default encodings.
            await discoverOnce()
            guard gen == generation else { return nil }
            if let dataTypeId = encodingToDataType[encodingId] {
                bumpRevisionNow()
                return dataTypeId
            }
            if discoveryIncomplete { noteTransient(encodingId) } else { unresolvable.insert(encodingId) }
            return nil
        }
        let dataTypeId = source.toString()
        encodingToDataType[encodingId] = dataTypeId
        await resolve(dataTypeId)
        if gen == generation { bumpRevisionNow() }
        return dataTypeId
    }

    /// Browse Structure/Enumeration subtypes and resolve every server type.
    /// An explicit call also retries types that failed before.
    @discardableResult
    func discoverServerTypes(limit: Int = 2000) async -> Int {
        await discover(limit: limit, explicit: true)
    }

    private func discover(limit: Int, explicit: Bool) async -> Int {
        // One discovery at a time (explicit or implicit via a missing encoding).
        if discoveryRunning, let discoveryTask { return await discoveryTask.value }
        if explicit {
            unresolvable = []
            transientFailures = [:]
            failedDictionaries = []
        }
        let task = Task { await self.runDiscovery(limit: limit) }
        discoveryTask = task
        discoveryRunning = true
        let count = await task.value
        if discoveryTask == task {
            discoveryRunning = false
            // Interrupted by a transport error: allow the implicit run again.
            if discoveryIncomplete { discoveryTask = nil }
        }
        flushRevision()
        return count
    }

    private func runDiscovery(limit: Int) async -> Int {
        guard let service else { return 0 }
        let gen = generation
        discoveryIncomplete = false
        let containers: Set<String> = ["i=22", "i=29", "i=12755", "i=12756"]
        var queue = [OPCUANodeId(numericId: 22), OPCUANodeId(numericId: 29)]
        var seen: Set<String> = []
        var found: [OPCUANodeId] = []
        while let node = queue.popLast(), found.count < limit {
            guard gen == generation else { return 0 }
            let refs: [OPCUAReferenceDescription]?
            do {
                refs = try await serverCall { try await service.browse(node, referenceType: OPCUANodeId(numericId: 45)) }
            } catch {
                discoveryIncomplete = true
                continue
            }
            for ref in refs ?? [] where seen.insert(ref.nodeId.toString()).inserted {
                if ref.nodeId.namespaceIndex != 0 {
                    found.append(ref.nodeId)
                    queue.append(ref.nodeId)
                } else if containers.contains(ref.nodeId.toString()) {
                    queue.append(ref.nodeId)
                }
            }
        }
        for id in found {
            guard gen == generation else { return 0 }
            _ = await resolveQuietly(id.toString())
        }
        return found.count
    }

    /// Implicit discovery runs once per connection (again after an
    /// interrupted run or a reconnect).
    private func discoverOnce() async {
        if let discoveryTask {
            _ = await discoveryTask.value
            return
        }
        _ = await discover(limit: 2000, explicit: false)
    }

    private func request(encoding encodingId: String) {
        let key = "enc:" + encodingId
        guard service != nil, !unresolvable.contains(encodingId), !isBackingOff(encodingId),
              pending.insert(key).inserted else { return }
        Task { [weak self] in
            _ = await self?.resolve(encoding: encodingId)
            self?.pending.remove(key)
        }
    }

    private func request(type dataTypeId: String) {
        guard service != nil, !unresolvable.contains(dataTypeId), !isBackingOff(dataTypeId),
              pending.insert(dataTypeId).inserted else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.resolve(dataTypeId)
            self.pending.remove(dataTypeId)
            self.bumpRevisionNow()
        }
    }

    private func isBackingOff(_ id: String) -> Bool {
        guard let failed = transientFailures[id] else { return false }
        if ContinuousClock.now - failed < Self.retryDelay { return true }
        transientFailures[id] = nil
        return false
    }

    private func noteTransient(_ id: String) {
        transientFailures[id] = .now
        logger.notice("Data type \(id, privacy: .public) is temporarily unavailable; retrying later")
        scheduleRetryBump()
    }

    /// Views that showed a raw value during an outage only ask again when
    /// they re-render, so re-render them once the backoff has run out.
    private func scheduleRetryBump() {
        guard !retryBumpScheduled else { return }
        retryBumpScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: Self.retryDelay + .milliseconds(100))
            guard let self else { return }
            self.retryBumpScheduled = false
            self.bumpRevisionNow()
        }
    }

    private func fetchLayout(_ id: String) async -> ResolvedDataType? {
        if let layout = layouts[id] { return layout }
        if unresolvable.contains(id) || service == nil || isBackingOff(id) { return nil }
        let outcome: LoadOutcome
        if let task = inFlight[id] {
            outcome = await task.value
        } else {
            let gen = generation
            let task = Task { await self.loadOutcome(id, generation: gen) }
            inFlight[id] = task
            outcome = await task.value
            if gen == generation {
                inFlight[id] = nil
                switch outcome {
                case .resolved: break
                case .missing:
                    unresolvable.insert(id)
                    logger.info("Data type \(id, privacy: .public) could not be resolved")
                case .transient:
                    noteTransient(id)
                }
            }
        }
        if case .resolved(let layout) = outcome { return layout }
        return nil
    }

    private func loadOutcome(_ id: String, generation gen: Int) async -> LoadOutcome {
        do {
            return try await loadLayout(id, generation: gen).map { .resolved($0) } ?? .missing
        } catch {
            return .transient
        }
    }

    /// Walks the field graph once; cycles are cut by `visited`.
    private func resolveDependencies(of root: ResolvedDataType) async {
        var queue = [root]
        var visited: Set<String> = []
        while let layout = queue.popLast() {
            guard case .structure(let id) = layout, visited.insert(id).inserted,
                  let def = definitions[id] else { continue }
            for field in def.fields {
                if let fieldLayout = await fetchLayout(field.dataTypeId) { queue.append(fieldLayout) }
            }
        }
    }

    private func loadLayout(_ id: String, generation gen: Int) async throws(TransientFailure) -> ResolvedDataType? {
        guard let service, let node = OPCUANodeId.parse(id) else { return nil }

        // 1. DataTypeDefinition attribute (UA 1.04+).
        if let value = try await serverCall({ try await service.readAttribute(23, of: node) }) {
            try Self.checkTransient(value.status)
            if value.status.isGood, case .extensionObject(let eo) = value.value.typedValue {
                let name = await displayName(of: node)
                guard gen == generation else { return nil }
                if var def = Self.parseDefinition(eo, dataTypeId: id, name: name) {
                    if def.isEnumeration {
                        // OptionSets: EnumDefinition under a UInteger supertype.
                        def.optionSetBase = try await optionSetBase(of: node)
                    } else if def.encodingId == nil || def.encodingId == "i=0" {
                        def = def.replacingEncoding(try await defaultBinaryEncoding(of: node)?.toString())
                    }
                    guard gen == generation else { return nil }
                    store(def)
                    return layouts[id]
                }
            }
        }

        // 2. No definition: decide by supertype.
        guard let parent = try await supertype(of: node), gen == generation else { return nil }
        let parentId = parent.toString()
        if parentId == "i=29" {
            guard let def = try await enumerationFromProperties(of: node, id: id), gen == generation else { return nil }
            store(def)
            return layouts[id]
        }
        if parentId == "i=22" {
            return try await dictionaryLayout(of: node, id: id, generation: gen)
        }
        guard let parentLayout = await fetchLayout(parentId), gen == generation else {
            if isBackingOff(parentId) { throw TransientFailure() }
            return nil
        }
        switch parentLayout {
        case .builtin(let base) where [3, 5, 7, 9].contains(base):
            // Unsigned subtype: an OptionSet when it carries OptionSetValues.
            if let def = try await optionSetFromProperties(of: node, id: id, base: base), gen == generation {
                store(def)
                return layouts[id]
            }
            layouts[id] = parentLayout
            return parentLayout
        case .builtin, .enumeration:
            layouts[id] = parentLayout
            return parentLayout
        case .structure:
            return try await dictionaryLayout(of: node, id: id, generation: gen)
        }
    }

    /// Adds a definition without a server (tests).
    func register(_ def: CustomDataTypeDefinition) {
        store(def)
    }

    private func store(_ def: CustomDataTypeDefinition) {
        definitions[def.dataTypeId] = def
        if let base = def.optionSetBase {
            layouts[def.dataTypeId] = .builtin(base)
        } else {
            layouts[def.dataTypeId] = def.isEnumeration ? .enumeration(def.dataTypeId) : .structure(def.dataTypeId)
        }
        if let enc = def.encodingId, enc != "i=0" {
            encodingToDataType[enc] = def.dataTypeId
        }
        scheduleRevisionBump()
    }

    // Server reads

    private static let transientStatusCodes: Set<UInt32> = [
        0x800A_0000, 0x8005_0000, 0x800D_0000, 0x8010_0000, 0x8025_0000, 0x8026_0000,
        0x8086_0000, 0x80AE_0000, 0x800E_0000, 0x800C_0000, 0x8085_0000, 0x8031_0000,
        0x8022_0000, 0x80AC_0000, 0x80AD_0000,
    ]
    private static let transientStatusNames = [
        "BadTimeout", "BadCommunicationError", "BadServerNotConnected", "BadTooManyOperations",
        "BadSessionIdInvalid", "BadSessionClosed", "BadSecureChannelClosed", "BadConnectionClosed",
        "BadServerHalted", "BadShutdown", "BadRequestTimeout", "BadNoCommunication",
        "BadSecureChannelIdInvalid", "BadDisconnect", "BadConnectionRejected",
    ]

    private static func checkTransient(_ status: OPCUAStatusCode) throws(TransientFailure) {
        if transientStatusCodes.contains(status.code & 0xFFFF_0000) { throw TransientFailure() }
    }

    /// Slice size for dictionaries read in chunks.
    static let dictionaryChunkLimit = 512 * 1024
    /// The value was too large for one response (not a missing dictionary).
    nonisolated static func isSizeLimit(_ code: UInt32) -> Bool {
        [0x8008_0000, 0x80B9_0000].contains(code & 0xFFFF_0000)
    }
    private static let sizeLimitStatusNames = ["BadEncodingLimitsExceeded", "BadResponseTooLarge"]

    private func isTransient(_ error: Error) -> Bool {
        if service?.isConnected != true { return true }
        if case OPCUAError.notConnected = error { return true }
        let text = error.localizedDescription
        return Self.transientStatusNames.contains { text.contains($0) }
    }

    /// A request whose permanent failure means "not there" (nil) and whose
    /// transport/session failure must not be cached.
    private func serverCall<T>(_ operation: () async throws -> T) async throws(TransientFailure) -> T? {
        do {
            return try await operation()
        } catch {
            if isTransient(error) { throw TransientFailure() }
            return nil
        }
    }

    private func displayName(of node: OPCUANodeId) async -> String {
        if let value = try? await service?.readAttribute(4, of: node),
           case .localizedText(let text) = value.value.typedValue, !text.isEmpty {
            return text
        }
        if let value = try? await service?.readAttribute(3, of: node) {
            let raw = value.value.typedValue.plainText
            return raw.split(separator: ":", maxSplits: 1).last.map(String.init) ?? raw
        }
        return node.toString()
    }

    private func supertype(of node: OPCUANodeId) async throws(TransientFailure) -> OPCUANodeId? {
        guard let service else { return nil }
        return try await serverCall {
            try await service.browse(node, referenceType: OPCUANodeId(numericId: 45),
                                     direction: .inverse, includeSubtypes: false)
        }?.first?.nodeId
    }

    /// Only a real "Default Binary" encoding; XML/JSON encodings can't be
    /// decoded by the binary codec.
    private func defaultBinaryEncoding(of node: OPCUANodeId) async throws(TransientFailure) -> OPCUANodeId? {
        guard let service,
              let refs = try await serverCall({ try await service.browse(node, referenceType: OPCUANodeId(numericId: 38)) })
        else { return nil }
        return refs.first { ref in
            let name = ref.browseName.split(separator: ":").last.map(String.init) ?? ref.browseName
            return name == "Default Binary" || name == "DefaultBinary"
        }?.nodeId
    }

    /// Builtin base (3/5/7/9) when an enumeration node derives from an
    /// unsigned integer, i.e. is an OptionSet; nil for a plain enumeration.
    private func optionSetBase(of node: OPCUANodeId) async throws(TransientFailure) -> UInt8? {
        guard let parent = try await supertype(of: node) else { return nil }
        let parentId = parent.toString()
        if parentId == "i=29" { return nil }
        // Abstract UInteger travels as Variant; UInt32 is the common width.
        if parentId == "i=28" { return 7 }
        guard case .builtin(let base)? = await fetchLayout(parentId), [3, 5, 7, 9].contains(base) else {
            if isBackingOff(parentId) { throw TransientFailure() }
            return nil
        }
        return base
    }

    /// OptionSet without a definition: names from OptionSetValues (index = bit).
    private func optionSetFromProperties(of node: OPCUANodeId, id: String,
                                         base: UInt8) async throws(TransientFailure) -> CustomDataTypeDefinition? {
        guard let service,
              let props = try await serverCall({ try await service.browse(node, referenceType: OPCUANodeId(numericId: 46)) }),
              let values = props.first(where: { $0.browseName.hasSuffix("OptionSetValues") }),
              let value = try await serverCall({ try await service.readValue(of: values.nodeId) }),
              case .array(let items) = value.value.typedValue else { return nil }
        let fields: [CustomDataTypeDefinition.EnumField] = items.enumerated().compactMap { index, item in
            let name = item.plainText
            return name.isEmpty ? nil : .init(value: Int64(index), name: name, displayName: name, description: "")
        }
        var def = CustomDataTypeDefinition(dataTypeId: id, name: await displayName(of: node), kind: .enumeration,
                                           encodingId: nil, baseDataTypeId: "i=\(base)", fields: [], enumFields: fields)
        def.optionSetBase = base
        return def
    }

    /// Enumeration without a definition: EnumStrings or EnumValues property.
    private func enumerationFromProperties(of node: OPCUANodeId, id: String) async throws(TransientFailure) -> CustomDataTypeDefinition? {
        guard let service,
              let props = try await serverCall({ try await service.browse(node, referenceType: OPCUANodeId(numericId: 46)) })
        else { return nil }
        var fields: [CustomDataTypeDefinition.EnumField] = []
        if let strings = props.first(where: { $0.browseName.hasSuffix("EnumStrings") }),
           let value = try await serverCall({ try await service.readValue(of: strings.nodeId) }),
           case .array(let items) = value.value.typedValue {
            for (index, item) in items.enumerated() {
                fields.append(.init(value: Int64(index), name: item.plainText, displayName: item.plainText, description: ""))
            }
        } else if let values = props.first(where: { $0.browseName.hasSuffix("EnumValues") }),
                  let value = try await serverCall({ try await service.readValue(of: values.nodeId) }),
                  case .array(let items) = value.value.typedValue {
            for item in items {
                guard let s = item.structureValue else { continue }
                let raw = s[field: "Value"].map { (try? $0.coercedInteger()) ?? 0 } ?? 0
                let name = s[field: "DisplayName"]?.plainText ?? String(raw)
                fields.append(.init(value: raw, name: name, displayName: name,
                                    description: s[field: "Description"]?.plainText ?? ""))
            }
        }
        return CustomDataTypeDefinition(dataTypeId: id, name: await displayName(of: node), kind: .enumeration,
                                        encodingId: nil, baseDataTypeId: "i=29", fields: [], enumFields: fields)
    }

    // 1.03 binary dictionaries

    private func dictionaryLayout(of node: OPCUANodeId, id: String,
                                  generation gen: Int) async throws(TransientFailure) -> ResolvedDataType? {
        guard let service, let encoding = try await defaultBinaryEncoding(of: node),
              let description = try await serverCall({
                  try await service.browse(encoding, referenceType: OPCUANodeId(numericId: 39))
              })?.first?.nodeId,
              let nameValue = try await serverCall({ try await service.readValue(of: description) }),
              let dictionaryNode = try await serverCall({
                  try await service.browse(description, referenceType: OPCUANodeId(numericId: 47), direction: .inverse)
              })?.first?.nodeId
        else { return nil }
        try Self.checkTransient(nameValue.status)
        let typeName = nameValue.value.typedValue.plainText
        guard let dictionary = try await loadDictionary(dictionaryNode, generation: gen) else { return nil }
        let key = dictionaryNode.toString()

        // Dictionaries this one imports types from, loaded on demand.
        var sources = [dictionary.targetNamespace: DictionaryTypeConverter.Source(key: key, dictionary: dictionary)]
        var pendingNamespaces = Array(dictionary.foreignNamespaces)
        while let uri = pendingNamespaces.popLast(), sources.count < 8 {
            guard sources[uri] == nil, let foreignNode = try await self.dictionaryNode(forNamespace: uri),
                  let foreign = try await loadDictionary(foreignNode, generation: gen) else { continue }
            sources[uri] = .init(key: foreignNode.toString(), dictionary: foreign)
            pendingNamespaces += foreign.foreignNamespaces.filter { sources[$0] == nil }
        }

        let name = await displayName(of: node)
        guard gen == generation, let root = sources[dictionary.targetNamespace] else { return nil }
        var converter = DictionaryTypeConverter(
            sources: sources, knownIds: dictionaryTypeIds,
            existing: Set(layouts.keys.filter { $0.hasPrefix("dict:") }),
            namespaceZeroIds: Self.namespaceZeroIds)
        let def = converter.convertRoot(typeName, in: root, dataTypeId: id, name: name, encodingId: encoding.toString())
        dictionaryTypeIds["\(key)#\(typeName)"] = id
        for nested in converter.definitions { store(nested) }
        if !converter.problems.isEmpty {
            logger.notice("Dictionary type \(typeName, privacy: .public): \(converter.problems.joined(separator: "; "), privacy: .public)")
        }
        guard let def else { return nil }
        store(def)
        return layouts[id]
    }

    /// Reads and parses a dictionary once, however many types ask for it.
    private func loadDictionary(_ node: OPCUANodeId, generation gen: Int) async throws(TransientFailure) -> BinaryDictionary? {
        let key = node.toString()
        if let dictionary = dictionaries[key] { return dictionary }
        if failedDictionaries.contains(key) { return nil }
        let outcome: DictionaryOutcome
        if let task = dictionaryTasks[key] {
            outcome = await task.value
        } else {
            let task = Task { [weak self] () -> DictionaryOutcome in
                guard let self, let service = self.service else { return .failed("not connected") }
                var value: OPCUADataValue?
                var sizeLimited = false
                do {
                    value = try await service.readValue(of: node)
                    sizeLimited = value.map { Self.isSizeLimit($0.status.code) } ?? false
                } catch {
                    if self.isTransient(error) { return .transient }
                    let text = error.localizedDescription
                    guard Self.sizeLimitStatusNames.contains(where: text.contains) else { return .failed(text) }
                    sizeLimited = true
                }
                let xml: Data
                if sizeLimited {
                    // Larger than one response may carry (MaxByteStringLength,
                    // message size): read it in slices instead of giving up.
                    let limit = Int(service.serverCapabilities.maxByteStringLength)
                    let chunk = limit > 0 ? min(limit, Self.dictionaryChunkLimit) : Self.dictionaryChunkLimit
                    do {
                        guard let data = try await service.readByteStringInChunks(of: node, chunkSize: chunk) else {
                            return .failed("no ByteString value")
                        }
                        xml = data
                    } catch {
                        return self.isTransient(error) ? .transient : .failed(error.localizedDescription)
                    }
                } else {
                    guard let value else { return .failed("no value") }
                    if Self.transientStatusCodes.contains(value.status.code & 0xFFFF_0000) { return .transient }
                    guard case .byteString(let bytes) = value.value.typedValue else {
                        return .failed(value.status.isGood ? "no ByteString value" : value.status.name)
                    }
                    xml = bytes
                }
                guard let parsed = await BinaryDictionary.parseInBackground(xml) else {
                    return .failed("XML can't be parsed (\(xml.count) bytes)")
                }
                return .loaded(parsed)
            }
            dictionaryTasks[key] = task
            outcome = await task.value
            if gen == generation {
                dictionaryTasks[key] = nil
                switch outcome {
                case .loaded(let dictionary): dictionaries[key] = dictionary
                case .failed(let reason):
                    failedDictionaries.insert(key)
                    logger.notice("Type dictionary \(key, privacy: .public) unavailable: \(reason, privacy: .public)")
                case .transient: break
                }
            }
        }
        guard gen == generation else { return nil }
        switch outcome {
        case .loaded(let dictionary): return dictionary
        case .failed: return nil
        case .transient: throw TransientFailure()
        }
    }

    /// DataTypeDictionary node for a namespace URI (children of
    /// OPCBinarySchema_TypeSystem with their NamespaceUri property).
    private func dictionaryNode(forNamespace uri: String) async throws(TransientFailure) -> OPCUANodeId? {
        if let map = namespaceDictionaries { return map[uri] }
        guard let service,
              let children = try await serverCall({
                  try await service.browse(OPCUANodeId(numericId: 93), referenceType: OPCUANodeId(numericId: 47))
              }) else { return nil }
        var map: [String: OPCUANodeId] = [:]
        for child in children {
            guard let props = try await serverCall({
                      try await service.browse(child.nodeId, referenceType: OPCUANodeId(numericId: 46))
                  }),
                  let property = props.first(where: { $0.browseName.hasSuffix("NamespaceUri") }),
                  let value = try await serverCall({ try await service.readValue(of: property.nodeId) }) else { continue }
            let namespace = value.value.typedValue.plainText
            if !namespace.isEmpty { map[namespace] = child.nodeId }
        }
        namespaceDictionaries = map
        return map[uri]
    }

    // Definition attribute parsing

    /// StructureDefinition (i=122) or EnumDefinition (i=123) body.
    static func parseDefinition(_ eo: ExtensionObjectValue, dataTypeId: String, name: String) -> CustomDataTypeDefinition? {
        var reader = OPCUABinaryReader(eo.body)
        do {
            switch eo.encodingId {
            case "i=122":
                let encodingId = try reader.readNodeId()
                let baseType = try reader.readNodeId()
                let rawKind = try reader.readInt32()
                let count = try reader.readInt32()
                var fields: [CustomDataTypeDefinition.Field] = []
                for _ in 0..<max(count, 0) {
                    let fieldName = try reader.readString() ?? ""
                    let description = try reader.readLocalizedText()
                    let dataType = try reader.readNodeId()
                    let valueRank = try reader.readInt32()
                    // A rank outside the defined range makes the definition unusable.
                    guard CustomDataTypeDefinition.Field.valueRankRange.contains(valueRank) else { return nil }
                    let dimCount = try reader.readInt32()
                    var dims: [UInt32] = []
                    for _ in 0..<max(dimCount, 0) { dims.append(try reader.readUInt32()) }
                    let maxLength = try reader.readUInt32()
                    let optional = try reader.readUInt8() != 0
                    fields.append(.init(name: fieldName, dataTypeId: dataType, valueRank: valueRank,
                                        arrayDimensions: dims, maxStringLength: maxLength,
                                        isOptional: optional, description: description))
                }
                return CustomDataTypeDefinition(
                    dataTypeId: dataTypeId, name: name,
                    kind: CustomDataTypeDefinition.Kind(rawValue: rawKind) ?? .structure,
                    encodingId: encodingId, baseDataTypeId: baseType, fields: fields, enumFields: [])
            case "i=123":
                let count = try reader.readInt32()
                var fields: [CustomDataTypeDefinition.EnumField] = []
                for _ in 0..<max(count, 0) {
                    let value = try reader.readInt64()
                    let displayName = try reader.readLocalizedText()
                    let description = try reader.readLocalizedText()
                    let fieldName = try reader.readString() ?? ""
                    fields.append(.init(value: value, name: fieldName, displayName: displayName, description: description))
                }
                return CustomDataTypeDefinition(dataTypeId: dataTypeId, name: name, kind: .enumeration,
                                                encodingId: nil, baseDataTypeId: "i=29", fields: [], enumFields: fields)
            default:
                return nil
            }
        } catch {
            return nil
        }
    }

    // Namespace 0 seeds

    nonisolated private static let builtinLayouts: [UInt32: UInt8] = {
        var map: [UInt32: UInt8] = [:]
        for id in 1...25 { map[UInt32(id)] = UInt8(id) }
        // Abstract numbers travel as Variant; well-known simple subtypes.
        for id: UInt32 in [26, 27, 28] { map[id] = 24 }
        for id: UInt32 in [290] { map[id] = 11 }
        for id: UInt32 in [294] { map[id] = 13 }
        for id: UInt32 in [288, 289, 17588, 20998] { map[id] = 7 }
        for id: UInt32 in [30, 2000, 2001, 2002, 2003, 16307, 311] { map[id] = 15 }
        for id: UInt32 in [291, 295, 12877, 12878, 12879, 12880, 12881, 23751, 24263] { map[id] = 12 }
        return map
    }()

    nonisolated private static let wellKnownStructureIds: [String: UInt32] = [
        "Range": 884, "EUInformation": 887, "TimeZoneDataType": 8912, "Argument": 296,
        "EnumValueType": 7594, "KeyValuePair": 14533, "BuildInfo": 338, "ServerStatusDataType": 862,
        "XVType": 12080, "ComplexNumberType": 12171, "DoubleComplexNumberType": 12172,
        "ThreeDVector": 18808, "ThreeDCartesianCoordinates": 18810, "ThreeDOrientation": 18812, "ThreeDFrame": 18814,
        "OptionSet": 12755,
    ]

    /// ns0 types a 1.03 dictionary may reference as "ua:Name". Enumerations
    /// resolve through the server; OptionSets are seeded below.
    nonisolated static let namespaceZeroIds: [String: UInt32] = wellKnownStructureIds.merging([
        "NamingRuleType": 120, "IdType": 256, "NodeClass": 257, "MessageSecurityMode": 302,
        "UserTokenType": 303, "ApplicationType": 307, "SecurityTokenRequestType": 315,
        "BrowseDirection": 510, "FilterOperator": 576, "TimestampsToReturn": 625,
        "DataChangeTrigger": 717, "DeadbandType": 718, "RedundancySupport": 851, "ServerState": 852,
        "ExceptionDeviationFormat": 890, "HistoryUpdateType": 11234, "PerformUpdateType": 11293,
        "OpenFileMode": 11939, "AxisScaleEnumeration": 12077, "StructureType": 98,
        "AccessLevelType": 15031, "AccessLevelExType": 15406, "AccessRestrictionType": 95,
        "EventNotifierType": 15033, "PermissionType": 94, "AttributeWriteMask": 347,
        "Duration": 290, "UtcTime": 294, "LocaleId": 295, "IntegerId": 288, "Counter": 289,
        "NumericRange": 291, "Index": 17588, "VersionTime": 20998,
    ]) { first, _ in first }

    private func seedWellKnown() {
        for (id, type) in Self.builtinLayouts { layouts["i=\(id)"] = .builtin(type) }
        layouts["i=29"] = .enumeration("i=29")

        func structure(_ id: UInt32, _ name: String, _ encoding: UInt32, _ fields: [(String, UInt32, Bool)]) {
            let def = CustomDataTypeDefinition(
                dataTypeId: "i=\(id)", name: name, kind: .structure, encodingId: "i=\(encoding)",
                baseDataTypeId: "i=22",
                fields: fields.map { .init(name: $0.0, dataTypeId: "i=\($0.1)", valueRank: $0.2 ? 1 : -1,
                                           arrayDimensions: [], maxStringLength: 0, isOptional: false, description: "") },
                enumFields: [])
            definitions[def.dataTypeId] = def
            layouts[def.dataTypeId] = .structure(def.dataTypeId)
            encodingToDataType["i=\(encoding)"] = def.dataTypeId
        }
        structure(884, "Range", 886, [("Low", 11, false), ("High", 11, false)])
        structure(887, "EUInformation", 889, [("NamespaceUri", 12, false), ("UnitId", 6, false),
                                               ("DisplayName", 21, false), ("Description", 21, false)])
        structure(8912, "TimeZoneDataType", 8917, [("Offset", 4, false), ("DaylightSavingInOffset", 1, false)])
        structure(296, "Argument", 298, [("Name", 12, false), ("DataType", 17, false), ("ValueRank", 6, false),
                                         ("ArrayDimensions", 7, true), ("Description", 21, false)])
        structure(7594, "EnumValueType", 8251, [("Value", 8, false), ("DisplayName", 21, false), ("Description", 21, false)])
        structure(14533, "KeyValuePair", 14846, [("Key", 20, false), ("Value", 24, false)])
        structure(338, "BuildInfo", 340, [("ProductUri", 12, false), ("ManufacturerName", 12, false),
                                          ("ProductName", 12, false), ("SoftwareVersion", 12, false),
                                          ("BuildNumber", 12, false), ("BuildDate", 294, false)])
        structure(862, "ServerStatusDataType", 864, [("StartTime", 294, false), ("CurrentTime", 294, false),
                                                     ("State", 852, false), ("BuildInfo", 338, false),
                                                     ("SecondsTillShutdown", 7, false), ("ShutdownReason", 21, false)])
        structure(12080, "XVType", 12090, [("X", 11, false), ("Value", 10, false)])
        structure(12171, "ComplexNumberType", 12181, [("Real", 10, false), ("Imaginary", 10, false)])
        structure(12172, "DoubleComplexNumberType", 12182, [("Real", 11, false), ("Imaginary", 11, false)])
        structure(18808, "3DVector", 18817, [("X", 11, false), ("Y", 11, false), ("Z", 11, false)])
        structure(18810, "3DCartesianCoordinates", 18819, [("X", 11, false), ("Y", 11, false), ("Z", 11, false)])
        structure(18812, "3DOrientation", 18821, [("A", 11, false), ("B", 11, false), ("C", 11, false)])
        structure(18814, "3DFrame", 18823, [("CartesianCoordinates", 18810, false), ("Orientation", 18812, false)])
        structure(12755, "OptionSet", 12765, [("Value", 15, false), ("ValidBits", 15, false)])

        // ns0 OptionSets (bit positions from Opc.Ua.NodeSet2.xml), so open62541
        // servers without DataTypeDefinition still show bit names.
        func optionSet(_ id: UInt32, _ name: String, _ base: UInt8, _ bits: [(String, Int64)]) {
            var def = CustomDataTypeDefinition(
                dataTypeId: "i=\(id)", name: name, kind: .enumeration, encodingId: nil, baseDataTypeId: "i=\(base)",
                fields: [], enumFields: bits.map { .init(value: $0.1, name: $0.0, displayName: $0.0, description: "") })
            def.optionSetBase = base
            definitions[def.dataTypeId] = def
            layouts[def.dataTypeId] = .builtin(base)
        }
        let accessBits: [(String, Int64)] = [("CurrentRead", 0), ("CurrentWrite", 1), ("HistoryRead", 2),
                                             ("HistoryWrite", 3), ("SemanticChange", 4), ("StatusWrite", 5),
                                             ("TimestampWrite", 6)]
        optionSet(15031, "AccessLevelType", 3, accessBits)
        optionSet(15406, "AccessLevelExType", 7, accessBits + [
            ("NonatomicRead", 8), ("NonatomicWrite", 9), ("WriteFullArrayOnly", 10), ("NoSubDataTypes", 11),
            ("NonVolatile", 12), ("Constant", 13)])
        optionSet(95, "AccessRestrictionType", 5, [("SigningRequired", 0), ("EncryptionRequired", 1),
                                                   ("SessionRequired", 2), ("ApplyRestrictionsToBrowse", 3)])
        optionSet(15033, "EventNotifierType", 3, [("SubscribeToEvents", 0), ("HistoryRead", 2), ("HistoryWrite", 3)])
        optionSet(94, "PermissionType", 7, [
            ("Browse", 0), ("ReadRolePermissions", 1), ("WriteAttribute", 2), ("WriteRolePermissions", 3),
            ("WriteHistorizing", 4), ("Read", 5), ("Write", 6), ("ReadHistory", 7), ("InsertHistory", 8),
            ("ModifyHistory", 9), ("DeleteHistory", 10), ("ReceiveEvents", 11), ("Call", 12),
            ("AddReference", 13), ("RemoveReference", 14), ("DeleteNode", 15), ("AddNode", 16)])
        optionSet(347, "AttributeWriteMask", 7, [
            "AccessLevel", "ArrayDimensions", "BrowseName", "ContainsNoLoops", "DataType", "Description",
            "DisplayName", "EventNotifier", "Executable", "Historizing", "InverseName", "IsAbstract",
            "MinimumSamplingInterval", "NodeClass", "NodeId", "Symmetric", "UserAccessLevel", "UserExecutable",
            "UserWriteMask", "ValueRank", "WriteMask", "ValueForVariableType", "DataTypeDefinition",
            "RolePermissions", "AccessRestrictions", "AccessLevelEx"].enumerated().map { ($0.element, Int64($0.offset)) })

        let states = ["Running", "Failed", "NoConfiguration", "Suspended", "Shutdown", "Test", "CommunicationFault", "Unknown"]
        definitions["i=852"] = CustomDataTypeDefinition(
            dataTypeId: "i=852", name: "ServerState", kind: .enumeration, encodingId: nil, baseDataTypeId: "i=29",
            fields: [], enumFields: states.enumerated().map { .init(value: Int64($0.offset), name: $0.element,
                                                                    displayName: $0.element, description: "") })
        layouts["i=852"] = .enumeration("i=852")
    }
}

extension CustomDataTypeDefinition {
    func replacingEncoding(_ encodingId: String?) -> CustomDataTypeDefinition {
        CustomDataTypeDefinition(dataTypeId: dataTypeId, name: name, kind: kind, encodingId: encodingId,
                                 baseDataTypeId: baseDataTypeId, fields: fields, enumFields: enumFields,
                                 enumBits: enumBits, optionSetBase: optionSetBase, optionalMaskBits: optionalMaskBits)
    }
}
