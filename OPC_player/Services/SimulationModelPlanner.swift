//
//  SimulationModelPlanner.swift
//  OPC_player
//
//  Turns a modeled NodeSet into the load plan of the embedded simulation
//  server: a Sendable snapshot taken on the MainActor, then (off the main
//  thread) placement, load order, method-argument handling, values and the
//  reference set. Pure value code, so it is unit-tested without a server.
//
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

// Snapshot

/// Node class as the planner sees it (a nonisolated copy of EditableNodeClass).
nonisolated enum SimNodeClass: Int, Sendable {
    case object, variable, method, objectType, variableType, referenceType, dataType, view

    var isType: Bool {
        switch self {
        case .objectType, .variableType, .referenceType, .dataType: return true
        default: return false
        }
    }

    /// Default load rank: types before instances (stable tie-break).
    var rank: Int {
        switch self {
        case .dataType: return 0
        case .referenceType: return 1
        case .objectType: return 2
        case .variableType: return 3
        case .object: return 4
        case .variable: return 5
        case .method: return 6
        case .view: return 7
        }
    }
}

/// Plain-value copy of an EditableNodeSet, safe to hand to a detached task.
nonisolated struct SimModelSnapshot: Sendable {
    nonisolated struct Reference: Sendable, Hashable {
        var type: String
        var isForward: Bool
        var target: String
    }

    nonisolated struct Argument: Sendable, Hashable {
        var name: String
        var dataType: String
        var valueRank: Int
        var description: String
    }

    nonisolated struct EnumValue: Sendable, Hashable {
        var name: String
        var value: Int64
        var description: String
    }

    nonisolated struct Field: Sendable, Hashable {
        var name: String
        var dataType: String
        var valueRank: Int
        var isOptional: Bool
    }

    nonisolated struct Node: Sendable {
        var nodeId: String
        var browseName: String
        var displayName: String
        var description: String = ""
        var nodeClass: SimNodeClass
        var parentNodeId: String = ""
        var dataType: String = ""
        var value: String = ""
        var accessLevel: UInt8 = 1
        var valueRank: Int = -1
        var arrayDimensions: String = ""
        var isAbstract = false
        var symmetric = false
        var inverseName: String = ""
        var writeMask: UInt32 = 0
        var eventNotifier: UInt8 = 0
        var historizing = false
        var minimumSamplingInterval: Double = 0
        var references: [Reference] = []
        var inputArguments: [Argument] = []
        var outputArguments: [Argument] = []
        /// NodeId value (i=78 …) of the modelled HasModellingRule target.
        var modellingRule: UInt32?
        var enumValues: [EnumValue] = []
        var structureFields: [Field] = []
    }

    var name: String
    var nodes: [Node]
    /// Alias name → NodeId string.
    var aliases: [String: String]
    /// Namespace table, index = namespace index used by the NodeIds.
    var namespaceUris: [String]
    var requiredModelUris: [String]
    /// Standard DataType names (Double, LocalizedText …) used by the model,
    /// resolved on the MainActor: name → NodeId string.
    var standardNames: [String: String] = [:]

    static let opcUaNamespaceUri = "http://opcfoundation.org/UA/"

    /// Namespace table with the OPC UA namespace at index 0. Sets built by
    /// `EditableNodeSet.init(from:)` list the file's URIs from index 0; the
    /// file's ns=1 then is their first entry.
    static func normalizedNamespaceTable(_ uris: [String]) -> [String] {
        var table = uris
        if table.first != opcUaNamespaceUri {
            table.insert(opcUaNamespaceUri, at: 0)
        }
        return table
    }

    /// Content hash, used to tell whether the editor model changed since it
    /// was loaded into the server (FNV-1a, stable across launches).
    var fingerprint: UInt64 {
        var hasher = SimFingerprint()
        hasher.add(name)
        for uri in namespaceUris { hasher.add(uri) }
        for node in nodes {
            hasher.add(node.nodeId); hasher.add(node.browseName); hasher.add(node.displayName)
            hasher.add(node.description); hasher.add(String(node.nodeClass.rawValue))
            hasher.add(node.parentNodeId); hasher.add(node.dataType); hasher.add(node.value)
            hasher.add(String(node.accessLevel)); hasher.add(String(node.valueRank))
            hasher.add(node.arrayDimensions); hasher.add(node.isAbstract ? "1" : "0")
            hasher.add(String(node.eventNotifier)); hasher.add(node.historizing ? "1" : "0")
            hasher.add(String(node.modellingRule ?? 0))
            for ref in node.references {
                hasher.add(ref.type); hasher.add(ref.isForward ? "f" : "i"); hasher.add(ref.target)
            }
            for arg in node.inputArguments + node.outputArguments {
                hasher.add(arg.name); hasher.add(arg.dataType); hasher.add(String(arg.valueRank))
            }
            for e in node.enumValues { hasher.add(e.name); hasher.add(String(e.value)) }
            for f in node.structureFields {
                hasher.add(f.name); hasher.add(f.dataType); hasher.add(String(f.valueRank))
                hasher.add(f.isOptional ? "o" : "m")
            }
        }
        return hasher.value
    }
}

nonisolated struct SimFingerprint {
    private(set) var value: UInt64 = 0xcbf29ce484222325

    mutating func add(_ text: String) {
        for byte in text.utf8 {
            value ^= UInt64(byte)
            value = value &* 0x100000001b3
        }
        value ^= 0x1f   // field separator
        value = value &* 0x100000001b3
    }
}

extension SimModelSnapshot {
    /// Copy the MainActor model. Linear in the model size; resolves the few
    /// distinct standard DataType names through the registry.
    @MainActor
    init(_ set: EditableNodeSet) {
        let aliasMap = Dictionary(set.aliases.map { ($0.name, $0.nodeId) }, uniquingKeysWith: { first, _ in first })
        var names = Set<String>()
        func note(_ raw: String) {
            let text = raw.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty, OPCUANodeId.parse(text) == nil, aliasMap[text] == nil else { return }
            names.insert(text)
        }

        var nodes: [Node] = []
        nodes.reserveCapacity(set.nodes.count)
        for n in set.nodes {
            note(n.dataType)
            n.inputArguments.forEach { note($0.dataType) }
            n.outputArguments.forEach { note($0.dataType) }
            n.structureFields.forEach { note($0.dataType) }
            nodes.append(Node(
                nodeId: n.nodeId,
                browseName: n.browseName,
                displayName: n.displayName,
                description: n.nodeDescription,
                nodeClass: SimNodeClass(n.nodeClass),
                parentNodeId: n.parentNodeId,
                dataType: n.dataType,
                value: n.value,
                accessLevel: n.accessLevel,
                valueRank: n.valueRank,
                arrayDimensions: n.arrayDimensions,
                isAbstract: n.isAbstract,
                symmetric: n.symmetric,
                inverseName: n.inverseName,
                writeMask: n.writeMask,
                eventNotifier: n.eventNotifier,
                historizing: n.historizing,
                minimumSamplingInterval: n.minimumSamplingInterval,
                references: n.references.map { Reference(type: $0.referenceType, isForward: $0.isForward, target: $0.targetNodeId) },
                inputArguments: n.inputArguments.map { Argument(name: $0.name, dataType: $0.dataType, valueRank: $0.valueRank, description: $0.description) },
                outputArguments: n.outputArguments.map { Argument(name: $0.name, dataType: $0.dataType, valueRank: $0.valueRank, description: $0.description) },
                modellingRule: n.modellingRule?.nodeIdValue,
                enumValues: n.enumValues.map { EnumValue(name: $0.name, value: $0.value, description: $0.valueDescription) },
                structureFields: n.structureFields.map {
                    Field(name: $0.name, dataType: $0.dataType, valueRank: $0.valueRank, isOptional: $0.isOptional)
                }
            ))
        }
        var standard: [String: String] = [:]
        for name in names {
            let resolved = OPCUADataTypeRegistry.resolveToNodeId(name, aliases: [])
            if resolved != name { standard[name] = resolved }
        }
        self.init(
            name: set.name,
            nodes: nodes,
            aliases: aliasMap,
            namespaceUris: Self.normalizedNamespaceTable(
                set.namespaceUris.sorted { $0.index < $1.index }.map(\.uri)),
            requiredModelUris: set.requiredModels.map(\.modelUri),
            standardNames: standard
        )
    }
}

extension SimNodeClass {
    @MainActor
    init(_ cls: EditableNodeClass) {
        switch cls {
        case .object:        self = .object
        case .variable:      self = .variable
        case .method:        self = .method
        case .objectType:    self = .objectType
        case .variableType:  self = .variableType
        case .referenceType: self = .referenceType
        case .dataType:      self = .dataType
        case .view:          self = .view
        }
    }
}

// Plan

/// Initial value as handed to the bridge.
nonisolated enum SimValue: Sendable, Equatable {
    case bool(Bool)
    case int(Int64, builtin: Int)
    case uint(UInt64, builtin: Int)
    case float(Float)
    case double(Double)
    case date(Date)
    case bytes(Data)
    case text(String)
    /// Element literals; the server parses them for the DataType.
    case array([String])
}

nonisolated struct SimArgumentPlan: Sendable, Equatable {
    var name: String
    var dataType: OPCUANodeId?
    var valueRank: Int32
    var description: String
}

/// One field of a modeled structured DataType (its StructureDefinition).
nonisolated struct SimStructureFieldPlan: Sendable, Equatable {
    var name: String
    var dataType: OPCUANodeId?
    var valueRank: Int32
    var isOptional: Bool
}

nonisolated struct SimNodePlan: Sendable {
    var nodeId: OPCUANodeId
    var browseName: String
    var browseNamespace: UInt16
    var displayName: String
    var description: String
    var nodeClass: SimNodeClass
    var parent: OPCUANodeId?
    var referenceToParent: OPCUANodeId?
    var noParent = false
    var typeDefinition: OPCUANodeId?
    var dataType: OPCUANodeId?
    var value: SimValue?
    var valueRank: Int32 = -1
    var arrayDimensions: [UInt32] = []
    var accessLevel: UInt8 = 1
    var writeMask: UInt32 = 0
    var isAbstract = false
    var symmetric = false
    var inverseName: String = ""
    var eventNotifier: UInt8 = 0
    var historizing = false
    var minimumSamplingInterval: Double = 0
    var simulate = false
    var inputArguments: [SimArgumentPlan] = []
    var outputArguments: [SimArgumentPlan] = []
    var inputArgumentsNodeId: OPCUANodeId?
    var outputArgumentsNodeId: OPCUANodeId?
    var enumValues: [SimModelSnapshot.EnumValue] = []
    var synthesizeEnumProperty = false
    /// Structured DataTypes: fields and the "Default Binary" encoding node.
    var structureFields: [SimStructureFieldPlan] = []
    var binaryEncodingId: OPCUANodeId?
}

/// A model node offered in a picker (event type, event source).
nonisolated struct SimNodeChoice: Sendable, Hashable, Identifiable {
    let nodeId: String
    let name: String
    var id: String { nodeId }
}

nonisolated struct SimReferencePlan: Sendable, Hashable {
    var source: OPCUANodeId
    var type: OPCUANodeId
    var target: OPCUANodeId
    var isForward: Bool
}

/// A node or reference the server (or the planner) could not load.
nonisolated struct SimServerLoadFailure: Sendable, Hashable, Identifiable {
    var id: Int
    var isReference: Bool
    var nodeId: String
    var browseName: String?
    var referenceType: String?
    var target: String?
    var statusCode: UInt32
    var message: String

    /// One line for logs and the clipboard.
    var line: String {
        let status = OPCUAStatusCode(code: statusCode).name
        let subject = isReference
            ? "\(nodeId) -[\(referenceType ?? "?")]-> \(target ?? "?")"
            : (browseName.map { "\(nodeId) (\($0))" } ?? nodeId)
        return "\(subject): \(message) (\(status))"
    }
}

nonisolated struct SimLoadPlan: Sendable {
    var nodes: [SimNodePlan]
    var references: [SimReferencePlan]
    var namespaces: [String]
    /// Elements the planner could not translate (unknown reference types,
    /// unresolvable targets, invalid NodeIds).
    var failures: [SimServerLoadFailure]
    /// Namespaces the model references but does not contain (e.g. DI).
    var missingNamespaces: [String]
    /// Non-fatal findings (unknown DataTypes, dependency cycles) for the log.
    var warnings: [String]
    var cycleCount: Int
}

// Planner

nonisolated enum SimModelPlanner {
    // Standard ReferenceTypes by browse name (ns=0).
    static let standardReferenceTypes: [String: UInt32] = [
        "References": 31, "NonHierarchicalReferences": 32, "HierarchicalReferences": 33,
        "HasChild": 34, "Organizes": 35, "HasEventSource": 36, "HasModellingRule": 37,
        "HasEncoding": 38, "HasDescription": 39, "HasTypeDefinition": 40, "GeneratesEvent": 41,
        "Aggregates": 44, "HasSubtype": 45, "HasProperty": 46, "HasComponent": 47,
        "HasNotifier": 48, "HasOrderedComponent": 49, "FromState": 51, "ToState": 52,
        "HasCause": 53, "HasEffect": 54, "HasHistoricalConfiguration": 56,
        "HasSubStateMachine": 117, "AlwaysGeneratesEvent": 3065, "HasTrueSubState": 9004,
        "HasFalseSubState": 9005, "HasCondition": 9006, "HasPubSubConnection": 14476,
        "DataSetToWriter": 14936, "HasGuard": 15112, "HasDataSetWriter": 15296,
        "HasDataSetReader": 15297, "HasAlarmSuppressionGroup": 16361, "AlarmGroupMember": 16362,
        "HasEffectDisable": 17276, "HasDictionaryEntry": 17597, "HasInterface": 17603,
        "HasAddIn": 17604, "HasEffectEnable": 17983, "HasEffectSuppressed": 17984,
        "HasEffectUnsuppressed": 17985, "HasWriterGroup": 18804, "HasReaderGroup": 18805,
        "AliasFor": 23469, "IsDeprecated": 25254, "HasStructuredComponent": 24136,
        "AssociatedWith": 24137, "UsesPriorityMappingTable": 25237, "HasLowerLayerInterface": 25238,
        "IsExecutableOn": 25253, "Controls": 25255, "Utilizes": 25256, "Requires": 25257,
        "IsPhysicallyConnectedTo": 25258, "RepresentsSameEntityAs": 25259,
        "RepresentsSameHardwareAs": 25260, "RepresentsSameFunctionalityAs": 25261,
        "IsHostedBy": 25262, "HasPhysicalComponent": 25263, "HasContainedComponent": 25264,
        "HasAttachedComponent": 25265, "IsExecutingOn": 25266, "HasPushedSecurityGroup": 25345,
    ]

    /// Hierarchical ns=0 ReferenceTypes usable to place a node below a parent,
    /// in order of preference (HasSubtype is for types and handled apart).
    static let placementPreference: [UInt32] = [47, 46, 49, 17604, 24136, 25263, 25264, 25265, 35, 36, 48, 44, 34, 33]
    static let hierarchicalStandard: Set<UInt32> = [33, 34, 35, 36, 44, 45, 46, 47, 48, 49, 17604, 24136,
                                                    25263, 25264, 25265, 14476, 15296, 15297, 18804, 18805]

    static let hasProperty = OPCUANodeId(numericId: 46)
    static let hasComponent = OPCUANodeId(numericId: 47)
    static let hasSubtype = OPCUANodeId(numericId: 45)
    static let hasTypeDefinition = OPCUANodeId(numericId: 40)
    static let hasModellingRule = OPCUANodeId(numericId: 37)
    static let propertyType = OPCUANodeId(numericId: 68)

    static let badNodeIdInvalid: UInt32 = 0x8033_0000
    static let badReferenceTypeIdInvalid: UInt32 = 0x804C_0000

    /// Resolution context built once per plan.
    nonisolated struct Context {
        let snapshot: SimModelSnapshot
        /// Canonical NodeId string → node index.
        var indexByKey: [String: Int] = [:]
        var parsedIds: [OPCUANodeId?] = []
        /// Model ReferenceType browse/display name → NodeId.
        var referenceTypeNames: [String: OPCUANodeId] = [:]
        /// Model ReferenceType key → supertype key.
        var referenceSupertype: [String: String] = [:]
        /// Child key → (parent index, reference type) from parents' forward references.
        var forwardParents: [String: (Int, OPCUANodeId)] = [:]

        init(_ snapshot: SimModelSnapshot) {
            self.snapshot = snapshot
            parsedIds = snapshot.nodes.map { SimModelPlanner.parseNodeId($0.nodeId) }
            for (i, id) in parsedIds.enumerated() {
                if let id, indexByKey[id.toString()] == nil { indexByKey[id.toString()] = i }
            }
            for (i, node) in snapshot.nodes.enumerated() where node.nodeClass == .referenceType {
                guard let id = parsedIds[i] else { continue }
                referenceTypeNames[SimModelPlanner.localName(node.browseName)] = id
                if !node.displayName.isEmpty, referenceTypeNames[node.displayName] == nil {
                    referenceTypeNames[node.displayName] = id
                }
            }
            for (i, node) in snapshot.nodes.enumerated() where node.nodeClass == .referenceType {
                guard let id = parsedIds[i] else { continue }
                if let superId = supertype(of: i) { referenceSupertype[id.toString()] = superId.toString() }
            }
            for (i, node) in snapshot.nodes.enumerated() {
                for ref in node.references where ref.isForward {
                    guard let type = resolveReferenceType(ref.type), isHierarchical(type),
                          type != SimModelPlanner.hasSubtype,
                          let target = resolveNodeId(ref.target) else { continue }
                    let key = target.toString()
                    if forwardParents[key] == nil { forwardParents[key] = (i, type) }
                }
            }
        }

        func resolveNodeId(_ raw: String) -> OPCUANodeId? {
            let text = raw.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { return nil }
            if let direct = SimModelPlanner.parseNodeId(text) { return direct }
            if let alias = snapshot.aliases[text], let id = SimModelPlanner.parseNodeId(alias) { return id }
            if let standard = snapshot.standardNames[text], let id = SimModelPlanner.parseNodeId(standard) { return id }
            return nil
        }

        func resolveReferenceType(_ raw: String) -> OPCUANodeId? {
            let text = raw.trimmingCharacters(in: .whitespaces)
            if let std = SimModelPlanner.standardReferenceTypes[text] { return OPCUANodeId(numericId: std) }
            if let alias = snapshot.aliases[text], let id = SimModelPlanner.parseNodeId(alias) { return id }
            if let modelled = referenceTypeNames[SimModelPlanner.localName(text)] { return modelled }
            return SimModelPlanner.parseNodeId(text)
        }

        func isHierarchical(_ type: OPCUANodeId) -> Bool {
            var key = type.toString()
            for _ in 0..<32 {
                if let id = SimModelPlanner.parseNodeId(key), id.namespaceIndex == 0, let n = UInt32(id.identifier),
                   id.identifierType == .numeric {
                    return SimModelPlanner.hierarchicalStandard.contains(n)
                }
                guard let next = referenceSupertype[key] else { return false }
                key = next
            }
            return false
        }

        /// Supertype of a type node: its inverse HasSubtype (what the editors
        /// set, EditableNode.supertypeId). A ParentNodeId is only a fallback
        /// for old data, since types no longer carry one.
        func supertype(of index: Int) -> OPCUANodeId? {
            let node = snapshot.nodes[index]
            for ref in node.references where !ref.isForward {
                if resolveReferenceType(ref.type) == SimModelPlanner.hasSubtype, let target = resolveNodeId(ref.target) {
                    return target
                }
            }
            if !node.parentNodeId.isEmpty, let p = resolveNodeId(node.parentNodeId) { return p }
            return nil
        }
    }

    nonisolated struct Placement: Equatable {
        var parent: OPCUANodeId?
        var reference: OPCUANodeId?
        var noParent = false
    }

    static func parseNodeId(_ raw: String) -> OPCUANodeId? {
        OPCUANodeId.parse(raw.trimmingCharacters(in: .whitespaces))
    }

    /// Browse name without the "N:" namespace prefix.
    static func localName(_ browseName: String) -> String {
        splitBrowseName(browseName).name
    }

    /// "1:Name" → (1, "Name"). NodeSet XML puts an unprefixed name in
    /// namespace 0, but the editor's wizard also writes unprefixed names for
    /// its own nodes (ns=1;s=Temperature → "Temperature"). Those keep the
    /// NodeId's namespace; standard instance declarations (InputArguments,
    /// EURange, EnumStrings …) and ns0 nodes stay in namespace 0.
    static func splitBrowseName(_ browseName: String, nodeNamespace: UInt16 = 0) -> (namespace: UInt16, name: String) {
        if let colon = browseName.firstIndex(of: ":"),
           let ns = UInt16(browseName[browseName.startIndex..<colon]) {
            return (ns, String(browseName[browseName.index(after: colon)...]))
        }
        if nodeNamespace == 0 || standardDeclarationNames.contains(browseName) { return (0, browseName) }
        return (nodeNamespace, browseName)
    }

    /// BrowseNames of ns0 instance declarations that models reuse unprefixed.
    static let standardDeclarationNames: Set<String> = [
        "InputArguments", "OutputArguments", "EnumStrings", "EnumValues", "EnumDictionaryEntries",
        "ValueAsText", "EURange", "InstrumentRange", "EngineeringUnits", "Definition", "ValuePrecision",
        "TrueState", "FalseState", "NodeVersion", "ViewVersion", "Icon", "LocalTime", "AllowNulls",
        "MaxStringLength", "MaxArrayLength", "MaxByteStringLength", "ValueAsDictionaryEntries",
        "Title", "AxisScaleType", "XAxisDefinition", "YAxisDefinition", "ZAxisDefinition", "AxisDefinition",
        "DataTypeVersion", "DictionaryFragment", "NamespaceUri", "NamespaceVersion",
        "NamespacePublicationDate", "IsNamespaceSubset", "StaticNodeIdTypes", "StaticNumericNodeIdRange",
        "StaticStringNodeIdPattern", "DefaultRolePermissions", "DefaultUserRolePermissions",
        "DefaultAccessRestrictions", "Default Binary", "Default XML", "Default JSON",
        "ImageUrl", "DisplayName", "ImageIndex", "OptionSetValues", "OptionSetLength", "Deprecated"
    ]

    /// Where an instance hangs: the modeled ParentNodeId, else the first
    /// inverse hierarchical reference, else a parent's forward reference.
    /// Nodes only referenced non-hierarchically (encodings) get no parent;
    /// anything else lands below Objects (Organizes, set by the server).
    static func placement(of index: Int, in ctx: Context) -> Placement {
        let node = ctx.snapshot.nodes[index]
        let inverse = node.references.filter { !$0.isForward }

        func preferred(_ candidates: [(OPCUANodeId, OPCUANodeId)]) -> (OPCUANodeId, OPCUANodeId)? {
            candidates.min { lhs, rhs in
                rankOf(lhs.1) < rankOf(rhs.1)
            }
        }
        func rankOf(_ type: OPCUANodeId) -> Int {
            if type.namespaceIndex == 0, let n = UInt32(type.identifier),
               let i = placementPreference.firstIndex(of: n) { return i }
            return placementPreference.count   // custom hierarchical types
        }
        let hierarchicalInverse: [(OPCUANodeId, OPCUANodeId)] = inverse.compactMap { ref in
            guard let type = ctx.resolveReferenceType(ref.type), type != hasSubtype,
                  ctx.isHierarchical(type), let target = ctx.resolveNodeId(ref.target) else { return nil }
            return (target, type)
        }

        if !node.parentNodeId.isEmpty, let parent = ctx.resolveNodeId(node.parentNodeId) {
            if let match = preferred(hierarchicalInverse.filter { $0.0 == parent }) {
                return Placement(parent: parent, reference: match.1)
            }
            if let key = ctx.parsedIds[index]?.toString(), let fwd = ctx.forwardParents[key],
               ctx.parsedIds[fwd.0] == parent {
                return Placement(parent: parent, reference: fwd.1)
            }
            return Placement(parent: parent, reference: defaultReference(for: node, in: ctx))
        }
        if let match = preferred(hierarchicalInverse) {
            return Placement(parent: match.0, reference: match.1)
        }
        if let key = ctx.parsedIds[index]?.toString(), let fwd = ctx.forwardParents[key],
           let parent = ctx.parsedIds[fwd.0] {
            return Placement(parent: parent, reference: fwd.1)
        }
        if (node.nodeClass == .object || node.nodeClass == .variable),
           inverse.contains(where: { ref in ctx.resolveReferenceType(ref.type).map { !ctx.isHierarchical($0) } ?? false }) {
            return Placement(parent: nil, reference: nil, noParent: true)
        }
        return Placement(parent: nil, reference: nil)
    }

    private static func defaultReference(for node: SimModelSnapshot.Node, in ctx: Context) -> OPCUANodeId {
        let typeDef = node.references.first { $0.isForward && ctx.resolveReferenceType($0.type) == hasTypeDefinition }
            .flatMap { ctx.resolveNodeId($0.target) }
        return typeDef == propertyType ? hasProperty : hasComponent
    }

    // swiftlint:disable:next function_body_length cyclomatic_complexity
    static func plan(_ snapshot: SimModelSnapshot) -> SimLoadPlan {
        let ctx = Context(snapshot)
        let nodes = snapshot.nodes
        let count = nodes.count
        var failures: [SimServerLoadFailure] = []
        var warnings: [String] = []
        func fail(_ isReference: Bool, _ nodeId: String, _ browseName: String?, refType: String? = nil,
                  target: String? = nil, status: UInt32, _ message: String) {
            failures.append(SimServerLoadFailure(id: failures.count, isReference: isReference, nodeId: nodeId,
                                                 browseName: browseName, referenceType: refType, target: target,
                                                 statusCode: status, message: message))
        }

        // Placement / supertype per node.
        var placements = [Placement](repeating: Placement(), count: count)
        for i in 0..<count {
            if nodes[i].nodeClass.isType {
                placements[i] = Placement(parent: ctx.supertype(of: i), reference: hasSubtype)
            } else {
                placements[i] = placement(of: i, in: ctx)
            }
        }
        func typeDefinition(_ i: Int) -> OPCUANodeId? {
            nodes[i].references.first { $0.isForward && ctx.resolveReferenceType($0.type) == hasTypeDefinition }
                .flatMap { ctx.resolveNodeId($0.target) }
        }
        let typeDefs = (0..<count).map(typeDefinition)
        let dataTypes = nodes.map { ctx.resolveNodeId($0.dataType) }

        // Method argument properties: the server creates them from the method
        // signature (with the modeled NodeIds), so they are not loaded twice.
        var argumentNodeOf: [Int: (method: Int, input: Bool)] = [:]
        for i in 0..<count where nodes[i].nodeClass == .variable {
            let local = localName(nodes[i].browseName)
            guard local == "InputArguments" || local == "OutputArguments" else { continue }
            var owners: [OPCUANodeId] = []
            if let p = placements[i].parent { owners.append(p) }
            owners += nodes[i].references.filter { !$0.isForward }.compactMap { ctx.resolveNodeId($0.target) }
            guard let methodIndex = owners.lazy.compactMap({ ctx.indexByKey[$0.toString()] })
                    .first(where: { nodes[$0].nodeClass == .method }) else { continue }
            let input = local == "InputArguments"
            let signature = input ? nodes[methodIndex].inputArguments : nodes[methodIndex].outputArguments
            // Without a parsed signature the modeled node is the only source.
            guard !signature.isEmpty else { continue }
            argumentNodeOf[i] = (methodIndex, input)
        }

        // Instance declarations (below a type, directly or nested) and their
        // properties keep static values.
        var declaration = [Bool?](repeating: nil, count: count)
        func isDeclaration(_ start: Int) -> Bool {
            var chain: [Int] = []
            var current = start
            var result = false
            for _ in 0..<64 {
                if let known = declaration[current] { result = known; break }
                chain.append(current)
                guard let parent = placements[current].parent,
                      let p = ctx.indexByKey[parent.toString()] else { result = false; break }
                if nodes[p].nodeClass == .objectType || nodes[p].nodeClass == .variableType { result = true; break }
                current = p
            }
            for c in chain { declaration[c] = result }
            return result
        }

        // Load order: dependencies (parent / supertype, TypeDefinition,
        // DataType, placement ReferenceType) before dependents.
        var deps = [[Int]](repeating: [], count: count)
        for i in 0..<count {
            var d: [Int] = []
            for id in [placements[i].parent, typeDefs[i], dataTypes[i], placements[i].reference] {
                if let id, let j = ctx.indexByKey[id.toString()], j != i { d.append(j) }
            }
            if let owner = argumentNodeOf[i] { d.append(owner.method) }
            deps[i] = d
        }
        let roots = (0..<count).sorted { a, b in
            let ra = nodes[a].nodeClass.rank, rb = nodes[b].nodeClass.rank
            return ra != rb ? ra < rb : a < b
        }
        var state = [UInt8](repeating: 0, count: count)   // 0 new, 1 on stack, 2 done
        var order: [Int] = []
        order.reserveCapacity(count)
        var cycles = 0
        for root in roots where state[root] == 0 {
            var stack: [(node: Int, next: Int)] = [(root, 0)]
            state[root] = 1
            while let top = stack.last {
                let list = deps[top.node]
                if top.next < list.count {
                    stack[stack.count - 1].next += 1
                    let dep = list[top.next]
                    if state[dep] == 0 {
                        state[dep] = 1
                        stack.append((dep, 0))
                    } else if state[dep] == 1 {
                        cycles += 1   // back edge: the server reports what fails
                    }
                } else {
                    state[top.node] = 2
                    order.append(top.node)
                    stack.removeLast()
                }
            }
        }

        // Children that already exist as EnumStrings / EnumValues.
        var hasEnumChild = Set<Int>()
        for i in 0..<count where nodes[i].nodeClass == .variable {
            let local = localName(nodes[i].browseName)
            guard local == "EnumStrings" || local == "EnumValues",
                  let parent = placements[i].parent, let p = ctx.indexByKey[parent.toString()] else { continue }
            hasEnumChild.insert(p)
        }

        var plans: [SimNodePlan] = []
        plans.reserveCapacity(count)
        var inputArgIds: [Int: OPCUANodeId] = [:]
        var outputArgIds: [Int: OPCUANodeId] = [:]
        for (i, owner) in argumentNodeOf {
            guard let id = ctx.parsedIds[i] else { continue }
            if owner.input { inputArgIds[owner.method] = id } else { outputArgIds[owner.method] = id }
        }

        var encodingIndex: [String: [OPCUANodeId]]?   // built on the first structured DataType
        for i in order {
            let node = nodes[i]
            guard let nodeId = ctx.parsedIds[i] else {
                fail(false, node.nodeId, node.browseName, status: badNodeIdInvalid, String(localized: "Invalid NodeId"))
                continue
            }
            if argumentNodeOf[i] != nil { continue }
            let bn = splitBrowseName(node.browseName.isEmpty ? node.displayName : node.browseName,
                                     nodeNamespace: nodeId.namespaceIndex)
            var plan = SimNodePlan(
                nodeId: nodeId,
                browseName: bn.name,
                browseNamespace: bn.namespace,
                displayName: node.displayName.isEmpty ? bn.name : node.displayName,
                description: node.description,
                nodeClass: node.nodeClass
            )
            let placement = placements[i]
            plan.parent = placement.parent
            plan.referenceToParent = node.nodeClass.isType ? nil : placement.reference
            plan.noParent = placement.noParent
            plan.typeDefinition = typeDefs[i]
            plan.dataType = dataTypes[i]
            if !node.dataType.isEmpty, dataTypes[i] == nil {
                warnings.append(String(localized: "\(node.nodeId): unknown DataType “\(node.dataType)”, BaseDataType is used"))
            }
            plan.valueRank = Int32(clamping: node.valueRank)
            plan.arrayDimensions = node.arrayDimensions
                .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == " " })
                .compactMap { UInt32($0) }
            plan.accessLevel = node.accessLevel
            plan.writeMask = node.writeMask
            plan.isAbstract = node.isAbstract
            plan.symmetric = node.symmetric
            plan.inverseName = node.inverseName
            plan.eventNotifier = node.eventNotifier
            plan.historizing = node.historizing
            plan.minimumSamplingInterval = node.minimumSamplingInterval
            if node.nodeClass == .variable || node.nodeClass == .variableType, !node.value.isEmpty {
                plan.value = value(from: node.value, dataType: dataTypes[i], valueRank: node.valueRank)
            }
            if node.nodeClass == .variable {
                plan.simulate = placement.reference != hasProperty
                    && typeDefs[i] != propertyType
                    && node.modellingRule == nil
                    && !isDeclaration(i)
            }
            if node.nodeClass == .method {
                plan.inputArguments = node.inputArguments.map { argument($0, ctx) }
                plan.outputArguments = node.outputArguments.map { argument($0, ctx) }
                plan.inputArgumentsNodeId = inputArgIds[i]
                plan.outputArgumentsNodeId = outputArgIds[i]
            }
            if node.nodeClass == .dataType, !node.enumValues.isEmpty {
                plan.enumValues = node.enumValues
                plan.synthesizeEnumProperty = !hasEnumChild.contains(i)
            }
            if node.nodeClass == .dataType, !node.structureFields.isEmpty {
                plan.structureFields = node.structureFields.map {
                    SimStructureFieldPlan(name: $0.name, dataType: ctx.resolveNodeId($0.dataType),
                                          valueRank: Int32(clamping: $0.valueRank), isOptional: $0.isOptional)
                }
                if encodingIndex == nil { encodingIndex = inverseEncodings(ctx) }
                plan.binaryEncodingId = binaryEncoding(of: i, ctx, inverse: encodingIndex ?? [:])
            }
            plans.append(plan)
        }

        // References: the modeled graph, minus what addNode already created
        // (TypeDefinition, supertypes) and with HasModellingRule from the
        // editor's ModellingRule field.
        var references: [SimReferencePlan] = []
        var seen = Set<SimReferencePlan>()
        for i in order {
            let node = nodes[i]
            guard let source = ctx.parsedIds[i] else { continue }
            var hasRuleReference = false
            for ref in node.references {
                guard let type = ctx.resolveReferenceType(ref.type) else {
                    fail(true, node.nodeId, node.browseName, refType: ref.type, target: ref.target,
                         status: badReferenceTypeIdInvalid, String(localized: "Unknown reference type “\(ref.type)”"))
                    continue
                }
                if type == hasTypeDefinition { continue }
                if type == hasModellingRule { hasRuleReference = true }
                guard let target = ctx.resolveNodeId(ref.target) else {
                    fail(true, node.nodeId, node.browseName, refType: ref.type, target: ref.target,
                         status: badNodeIdInvalid, String(localized: "Unresolvable target “\(ref.target)”"))
                    continue
                }
                if type == hasSubtype {
                    // A type's supertype is set when the type is created; a stale
                    // second HasSubtype would give it two supertypes.
                    let sub = ref.isForward ? target : source
                    if let j = ctx.indexByKey[sub.toString()], nodes[j].nodeClass.isType { continue }
                }
                let entry = SimReferencePlan(source: source, type: type, target: target, isForward: ref.isForward)
                if seen.insert(entry).inserted { references.append(entry) }
            }
            if let rule = node.modellingRule, !hasRuleReference {
                let entry = SimReferencePlan(source: source, type: hasModellingRule,
                                             target: OPCUANodeId(numericId: rule), isForward: true)
                if seen.insert(entry).inserted { references.append(entry) }
            }
        }

        return SimLoadPlan(nodes: plans, references: references, namespaces: snapshot.namespaceUris,
                           failures: failures, missingNamespaces: missingNamespaces(snapshot, ctx),
                           warnings: warnings + (cycles > 0 ? [String(localized: "\(cycles) dependency cycles in the model")] : []),
                           cycleCount: cycles)
    }

    /// ns0 event types a model's event type may derive from. Condition types
    /// are left out: open62541 fires those only through its A&C API.
    static let standardEventTypes: Set<UInt32> = [2041, 2052, 2130, 2131, 2132, 2133, 11436, 11446]
    static let maxEventSourceChoices = 500

    /// Model ObjectTypes deriving from an event type, and model Objects below
    /// the Objects folder that can be the origin of the simulated event.
    static func eventChoices(_ plan: SimLoadPlan) -> (types: [SimNodeChoice], sources: [SimNodeChoice]) {
        var byKey: [String: SimNodePlan] = [:]
        for node in plan.nodes where byKey[node.nodeId.toString()] == nil { byKey[node.nodeId.toString()] = node }

        func standardRoot(_ start: SimNodePlan) -> OPCUANodeId? {
            var current = start
            for _ in 0..<64 {
                guard let parent = current.parent else { return nil }
                if parent.namespaceIndex == 0 { return parent }
                guard let next = byKey[parent.toString()] else { return nil }
                current = next
            }
            return nil
        }
        func isStandard(_ id: OPCUANodeId?, in set: Set<UInt32>) -> Bool {
            guard let id, id.namespaceIndex == 0, id.identifierType == .numeric,
                  let n = UInt32(id.identifier) else { return false }
            return set.contains(n)
        }
        func choice(_ node: SimNodePlan) -> SimNodeChoice {
            SimNodeChoice(nodeId: node.nodeId.toString(), name: node.displayName.isEmpty ? node.browseName : node.displayName)
        }

        let types = plan.nodes
            .filter { $0.nodeClass == .objectType && isStandard(standardRoot($0), in: standardEventTypes) }
            .map(choice)
        var sources: [SimNodeChoice] = []
        for node in plan.nodes where node.nodeClass == .object && !node.noParent {
            // Without a parent the server places the object below Objects.
            let below: Bool
            if node.parent == nil {
                below = true
            } else {
                // Instance chain up to ns0; a type on the way means an instance declaration.
                var current = node
                var reached: OPCUANodeId?
                var throughType = false
                for _ in 0..<64 {
                    guard let parent = current.parent else { break }
                    if parent.namespaceIndex == 0 { reached = parent; break }
                    guard let next = byKey[parent.toString()] else { break }
                    if next.nodeClass.isType { throughType = true; break }
                    current = next
                }
                below = !throughType && isStandard(reached, in: [85, 2253])
            }
            if below { sources.append(choice(node)) }
            if sources.count >= maxEventSourceChoices { break }
        }
        return (types, sources)
    }

    static let hasEncoding = OPCUANodeId(numericId: 38)

    /// Encoding objects pointing back to their DataType (inverse HasEncoding):
    /// DataType key → encodings.
    static func inverseEncodings(_ ctx: Context) -> [String: [OPCUANodeId]] {
        var result: [String: [OPCUANodeId]] = [:]
        for (j, node) in ctx.snapshot.nodes.enumerated() where node.nodeClass == .object {
            guard let id = ctx.parsedIds[j] else { continue }
            for ref in node.references where !ref.isForward && ctx.resolveReferenceType(ref.type) == hasEncoding {
                if let type = ctx.resolveNodeId(ref.target) { result[type.toString(), default: []].append(id) }
            }
        }
        return result
    }

    /// The DataType's "Default Binary" encoding object, from its forward
    /// HasEncoding references or the encodings' inverse ones.
    static func binaryEncoding(of index: Int, _ ctx: Context, inverse: [String: [OPCUANodeId]]) -> OPCUANodeId? {
        let nodes = ctx.snapshot.nodes
        guard let typeId = ctx.parsedIds[index] else { return nil }
        var candidates: [OPCUANodeId] = []
        for ref in nodes[index].references where ref.isForward && ctx.resolveReferenceType(ref.type) == hasEncoding {
            if let target = ctx.resolveNodeId(ref.target) { candidates.append(target) }
        }
        for id in inverse[typeId.toString()] ?? [] where !candidates.contains(id) { candidates.append(id) }
        func name(_ id: OPCUANodeId) -> String? {
            ctx.indexByKey[id.toString()].map { localName(nodes[$0].browseName) }
        }
        if let binary = candidates.first(where: { name($0) == "Default Binary" }) { return binary }
        let others = candidates.filter { name($0) != "Default XML" && name($0) != "Default JSON" }
        return others.count == 1 ? others[0] : nil
    }

    private static func argument(_ arg: SimModelSnapshot.Argument, _ ctx: Context) -> SimArgumentPlan {
        SimArgumentPlan(name: arg.name, dataType: arg.dataType.isEmpty ? nil : ctx.resolveNodeId(arg.dataType),
                        valueRank: Int32(clamping: arg.valueRank), description: arg.description)
    }

    /// Namespaces of the table (besides OPC UA) that the model points into
    /// without containing a single node of them, plus required models
    /// missing from the table: references into them will be rejected.
    static func missingNamespaces(_ snapshot: SimModelSnapshot, _ ctx: Context) -> [String] {
        var populated = Set<UInt16>([0])
        for id in ctx.parsedIds { if let id { populated.insert(id.namespaceIndex) } }
        var referenced = Set<UInt16>()
        for node in snapshot.nodes {
            for ref in node.references {
                if let t = ctx.resolveNodeId(ref.target) { referenced.insert(t.namespaceIndex) }
            }
            if let p = ctx.resolveNodeId(node.parentNodeId) { referenced.insert(p.namespaceIndex) }
            if let d = ctx.resolveNodeId(node.dataType) { referenced.insert(d.namespaceIndex) }
        }
        var missing: [String] = []
        for ns in referenced.subtracting(populated).sorted() {
            missing.append(Int(ns) < snapshot.namespaceUris.count ? snapshot.namespaceUris[Int(ns)] : "ns=\(ns)")
        }
        for uri in snapshot.requiredModelUris where uri != SimModelSnapshot.opcUaNamespaceUri {
            if !snapshot.namespaceUris.contains(uri), !missing.contains(uri) { missing.append(uri) }
        }
        return missing
    }

    /// Initial value for a DataType. Arrays (ValueRank ≥ 0, or Any /
    /// ScalarOrOneDimension with several elements) travel as element
    /// literals; scalars of ns=0 builtin types are typed here; everything
    /// else is a literal the server parses for the DataType.
    static func value(from raw: String, dataType: OPCUANodeId?, valueRank: Int) -> SimValue? {
        let builtin: UInt32? = dataType.flatMap {
            $0.namespaceIndex == 0 && $0.identifierType == .numeric ? UInt32($0.identifier) : nil
        }
        // NodeId lists use "," only; ";" is part of "ns=1;i=5".
        let allowSemicolon = builtin != 17 && builtin != 18
        if valueRank >= 0 {
            return .array(NodeSetValueFormat.splitList(raw, allowSemicolon: allowSemicolon))
        }
        var text = raw
        if valueRank == -2 || valueRank == -3 {
            let items = NodeSetValueFormat.splitList(raw, allowSemicolon: allowSemicolon)
            if items.count > 1 { return .array(items) }
            if let single = items.first { text = single }
        }
        return scalar(from: text, builtin: builtin)
    }

    static func scalar(from raw: String, builtin: UInt32?) -> SimValue? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        switch builtin {
        case 1:
            switch text.lowercased() {
            case "true", "1", "yes", "on": return .bool(true)
            case "false", "0", "no", "off", "": return .bool(false)
            default: return nil
            }
        case 2: return Int8(text).map { .int(Int64($0), builtin: 2) }
        case 3: return UInt8(text).map { .uint(UInt64($0), builtin: 3) }
        case 4: return Int16(text).map { .int(Int64($0), builtin: 4) }
        case 5: return UInt16(text).map { .uint(UInt64($0), builtin: 5) }
        case 6: return Int32(text).map { .int(Int64($0), builtin: 6) }
        case 7: return UInt32(text).map { .uint(UInt64($0), builtin: 7) }
        case 8: return Int64(text).map { .int($0, builtin: 8) }
        case 9: return UInt64(text).map { .uint($0, builtin: 9) }
        case 10: return Float(text).map { .float($0) }
        case 11: return Double(text).map { .double($0) }
        case 13: return parseISODate(text).map { .date($0) }
        case 15: return .bytes(Data(base64Encoded: text) ?? Data(raw.utf8))
        default: return .text(raw)
        }
    }

    static func parseISODate(_ text: String) -> Date? {
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) {
            return date
        }
        return try? Date.ISO8601FormatStyle().parse(text)
    }
}
