//
//  EditableNodeSet.swift
//  OPC_player
//
//  Editable data models for NodeSet creation and editing
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import SwiftUI

// Editable NodeSet

@MainActor
@Observable
final class EditableNodeSet: Identifiable {
    let id = UUID()
    var name: String { didSet { noteNodeSetModelChange() } }
    /// Index of the model's own namespace in `namespaceUris` (normally 1).
    var modelNamespaceIndex: Int = 1 { didSet { noteNodeSetModelChange() } }
    var version: String { didSet { noteNodeSetModelChange() } }
    var publicationDate: Date { didSet { noteNodeSetModelChange() } }
    var namespaceUris: [EditableNamespace] { didSet { noteNodeSetModelChange() } }
    var aliases: [EditableAlias] { didSet { noteNodeSetModelChange() } }
    var nodes: [EditableNode] { didSet { noteNodeSetModelChange() } }
    var requiredModels: [EditableRequiredModel] { didSet { noteNodeSetModelChange() } }
    /// Attributes of the main `<Model>` without a dedicated field (XmlSchemaUri,
    /// ModelVersion, …), re-exported unchanged.
    var modelExtraAttributes: [NodeSetXMLAttribute] = [] { didSet { noteNodeSetModelChange() } }
    /// Further `<Model>` entries of an imported file, re-exported unchanged.
    var additionalModels: [NodeSetModelInfo] = [] { didSet { noteNodeSetModelChange() } }
    /// Raw `<Extensions>` element of an imported NodeSet, re-exported unchanged.
    var extensionsXml: String? { didSet { noteNodeSetModelChange() } }

    var createdAt: Date
    var modifiedAt: Date

    // Monotonic NodeId counter (ns=<model>;i=…). Seeded to max(existing)+1 on
    // import so deleting the highest node can't cause ID reuse; generateNodeId()
    // additionally skips ids that are occupied (manual edits bypass addNode).
    private var nextNodeId: Int = 1001

    /// The model URI. It is the namespace table entry of the model namespace
    /// (not a separate field), so `<Model ModelUri>` and `<NamespaceUris>`
    /// cannot drift apart when either is edited.
    var namespaceUri: String {
        get { namespaceUris.first { $0.index == modelNamespaceIndex }?.uri ?? "" }
        set {
            if let entry = namespaceUris.first(where: { $0.index == modelNamespaceIndex }) {
                entry.uri = newValue
            } else {
                let index = max(namespaceUris.count, 1)
                namespaceUris.append(EditableNamespace(index: index, uri: newValue))
                modelNamespaceIndex = index
            }
        }
    }

    init(
        name: String = "NewNodeSet",
        namespaceUri: String = "http://example.org/UA/",
        version: String = "1.0.0"
    ) {
        self.name = name
        self.version = version
        self.publicationDate = Date()
        self.namespaceUris = [
            EditableNamespace(index: 0, uri: NodeSetStandardIds.opcUaNamespaceUri),
            EditableNamespace(index: 1, uri: namespaceUri)
        ]
        self.aliases = Self.defaultAliases()
        self.nodes = []
        self.requiredModels = [
            EditableRequiredModel(
                modelUri: NodeSetStandardIds.opcUaNamespaceUri,
                version: "1.05.03",
                publicationDate: "2023-12-15T00:00:00Z"
            )
        ]
        self.createdAt = Date()
        self.modifiedAt = Date()
    }

    /// Import from a parsed NodeSet. The namespace table keeps the file's
    /// indices (ns=0 first); the model namespace is the one of the first
    /// `<Model>`, its PublicationDate is kept (not the import date).
    init(from parsed: NodeSetParser.ParsedNodeSet) {
        let table = NodeSetImportSupport.namespaceTable(parsed.namespaceUris)
        let mainModel = parsed.models.first
        self.name = parsed.sourceFile.replacingOccurrences(of: ".xml", with: "")
        self.version = mainModel?.version ?? "1.0.0"
        self.publicationDate = Self.parseDateTime(mainModel?.publicationDate) ?? parsed.parseDate
        self.namespaceUris = table.enumerated().map { EditableNamespace(index: $0.offset, uri: $0.element) }
        if let modelUri = mainModel?.modelUri, let index = table.firstIndex(of: modelUri) {
            self.modelNamespaceIndex = index
        } else {
            self.modelNamespaceIndex = table.count > 1 ? 1 : 0
        }
        self.aliases = parsed.aliasList.map { EditableAlias(name: $0.name, nodeId: $0.nodeId) }

        let aliasMap = NodeSetStandardIds.aliasMap(parsed.aliasList.map { ($0.name, $0.nodeId) })
        self.nodes = parsed.nodes.map { parsedNode in
            let node = EditableNode(from: parsedNode)
            node.adoptModellingRule(aliases: aliasMap)
            return node
        }

        self.requiredModels = (mainModel?.requiredModels ?? []).map { req in
            EditableRequiredModel(
                modelUri: req.modelUri,
                version: req.version,
                publicationDate: req.publicationDate,
                extraAttributes: req.extraAttributes
            )
        }
        self.modelExtraAttributes = mainModel?.extraAttributes ?? []
        self.additionalModels = parsed.models.dropFirst().map { model in
            NodeSetModelInfo(
                modelUri: model.modelUri, version: model.version,
                publicationDate: model.publicationDate,
                requiredModels: model.requiredModels.map {
                    NodeSetRequiredModelInfo(modelUri: $0.modelUri, version: $0.version,
                                             publicationDate: $0.publicationDate,
                                             extraAttributes: $0.extraAttributes)
                },
                extraAttributes: model.extraAttributes)
        }
        self.extensionsXml = parsed.extensionsXml

        self.createdAt = parsed.parseDate
        self.modifiedAt = Date()

        // Seed the NodeId counter past the highest imported model id.
        reseedNodeIdCounter()
    }

    /// xs:dateTime with or without fractional seconds.
    static func parseDateTime(_ text: String?) -> Date? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    /// Reseed the monotonic NodeId counter to max(existing model-namespace
    /// numeric id) + 1 (fallback 1001), so generated IDs never collide with
    /// imported or copied nodes even after the highest node was deleted.
    func reseedNodeIdCounter() {
        let maxExistingId = occupiedLocalNumericIds().max() ?? 1000
        nextNodeId = min(maxExistingId + 1, Self.maxNumericId)
    }

    private static let maxNumericId = Int(UInt32.max)

    /// Numeric identifier of a `ns=<namespace>;i=N` NodeId string, else nil.
    static func localNumericId(of nodeId: String, namespace: Int = 1) -> Int? {
        guard let parsed = OPCUANodeId.parse(nodeId),
              Int(parsed.namespaceIndex) == namespace,
              parsed.identifierType == .numeric,
              let value = UInt32(parsed.identifier) else { return nil }
        return Int(value)
    }

    /// Namespace used for generated NodeIds (the model namespace, at least 1).
    var idNamespace: Int { max(modelNamespaceIndex, 1) }

    /// Set of numeric model-namespace identifiers currently used by nodes.
    private func occupiedLocalNumericIds() -> Set<Int> {
        let namespace = idNamespace
        return Set(nodes.compactMap { Self.localNumericId(of: $0.nodeId, namespace: namespace) })
    }

    /// Pull the counter past a manually assigned model-namespace id (add or
    /// edit), so later generated ids continue above it. Call after editing a NodeId.
    func noteAssignedNodeId(_ nodeId: String) {
        guard let value = Self.localNumericId(of: nodeId, namespace: idNamespace),
              value >= nextNodeId, value < Self.maxNumericId else { return }
        nextNodeId = value + 1
    }

    static func defaultAliases() -> [EditableAlias] {
        [
            EditableAlias(name: "Boolean", nodeId: "i=1"),
            EditableAlias(name: "SByte", nodeId: "i=2"),
            EditableAlias(name: "Byte", nodeId: "i=3"),
            EditableAlias(name: "Int16", nodeId: "i=4"),
            EditableAlias(name: "UInt16", nodeId: "i=5"),
            EditableAlias(name: "Int32", nodeId: "i=6"),
            EditableAlias(name: "UInt32", nodeId: "i=7"),
            EditableAlias(name: "Int64", nodeId: "i=8"),
            EditableAlias(name: "UInt64", nodeId: "i=9"),
            EditableAlias(name: "Float", nodeId: "i=10"),
            EditableAlias(name: "Double", nodeId: "i=11"),
            EditableAlias(name: "String", nodeId: "i=12"),
            EditableAlias(name: "DateTime", nodeId: "i=13"),
            EditableAlias(name: "Guid", nodeId: "i=14"),
            EditableAlias(name: "ByteString", nodeId: "i=15"),
            EditableAlias(name: "Organizes", nodeId: "i=35"),
            EditableAlias(name: "HasModellingRule", nodeId: "i=37"),
            EditableAlias(name: "HasTypeDefinition", nodeId: "i=40"),
            EditableAlias(name: "HasSubtype", nodeId: "i=45"),
            EditableAlias(name: "HasProperty", nodeId: "i=46"),
            EditableAlias(name: "HasComponent", nodeId: "i=47"),
            EditableAlias(name: "HasEncoding", nodeId: "i=38"),
            EditableAlias(name: "HasDescription", nodeId: "i=39"),
        ]
    }

    var aliasMap: [String: String] {
        NodeSetStandardIds.aliasMap(aliases.map { ($0.name, $0.nodeId) })
    }

    func touch() {
        modifiedAt = Date()
    }

    // Node Management

    func addNode(_ node: EditableNode) {
        nodes.append(node)
        noteAssignedNodeId(node.nodeId)
        touch()
    }

    /// Remove one node and the subtree it owns (see `removeNodes`).
    func removeNode(_ node: EditableNode) {
        removeNodes([node])
    }

    /// Nodes `roots` own, transitively: children attached by an Aggregates
    /// reference (HasComponent, HasProperty, …, in either direction) or by
    /// ParentNodeId. Organizes / HasSubtype never cascade, and a child that
    /// still has another parent outside the removal set is kept.
    func descendants(of roots: [EditableNode]) -> [EditableNode] {
        let graph = HierarchyIndex(nodes: nodes, aliases: aliasMap)
        var removal = Set(roots.map(\.nodeId))
        var frontier = roots.map(\.nodeId)
        var pending = Set<String>()
        // Fixpoint: a child becomes removable once all its parents are removed.
        while !frontier.isEmpty {
            for parent in frontier {
                for child in graph.ownedChildren[parent] ?? [] where !removal.contains(child) {
                    pending.insert(child)
                }
            }
            frontier = []
            for child in pending {
                let otherParents = (graph.parents[child] ?? []).subtracting(removal)
                    .filter { graph.byId[$0] != nil }
                if otherParents.isEmpty {
                    removal.insert(child)
                    frontier.append(child)
                }
            }
            pending.subtract(removal)
        }
        let rootIds = Set(roots.map(\.id))
        return nodes.filter { removal.contains($0.nodeId) && !rootIds.contains($0.id) }
    }

    /// `root` and every node it owns transitively (Aggregates / ParentNodeId),
    /// regardless of further parents.
    func ownedSubtree(of root: EditableNode) -> [EditableNode] {
        let graph = HierarchyIndex(nodes: nodes, aliases: aliasMap)
        var visited: Set<String> = [root.nodeId]
        var queue = [root.nodeId]
        var result = [root]
        while let next = queue.popLast() {
            for child in graph.ownedChildren[next] ?? [] where visited.insert(child).inserted {
                guard let node = graph.byId[child] else { continue }
                result.append(node)
                queue.append(child)
            }
        }
        return result
    }

    /// Remove `roots` (plus, with `cascade`, the subtree they own) and clean
    /// up referential integrity: references to removed nodes are dropped and a
    /// ParentNodeId pointing at a removed node is cleared. Returns the removed nodes.
    @discardableResult
    func removeNodes(_ roots: [EditableNode], cascade: Bool = true) -> [EditableNode] {
        let rootIds = Set(roots.map(\.id))
        let removedNodes = nodes.filter { rootIds.contains($0.id) } + (cascade ? descendants(of: roots) : [])
        guard !removedNodes.isEmpty else { return [] }
        let removedIds = Set(removedNodes.map(\.id))
        let removedNodeIds = Set(removedNodes.map(\.nodeId))
        // A NodeId may be duplicated; only drop references when no node with
        // that NodeId survives.
        let survivingNodeIds = Set(nodes.filter { !removedIds.contains($0.id) }.map(\.nodeId))
        let goneNodeIds = removedNodeIds.subtracting(survivingNodeIds)

        nodes.removeAll { removedIds.contains($0.id) }
        for node in nodes {
            if node.references.contains(where: { goneNodeIds.contains($0.targetNodeId) }) {
                node.references.removeAll { goneNodeIds.contains($0.targetNodeId) }
            }
            if goneNodeIds.contains(node.parentNodeId) {
                node.parentNodeId = ""
            }
        }
        touch()
        return removedNodes
    }

    /// Deep-copy `node` and the subtree it owns with fresh NodeIds. References
    /// inside the subtree are rewritten to the copies; standard children the
    /// exporter synthesizes (InputArguments, EnumStrings, Default Binary, …)
    /// are not copied, so the copy never shares children with the original.
    func duplicateNode(_ node: EditableNode) -> EditableNode {
        let aliases = aliasMap
        let subtree = ownedSubtree(of: node)
        let derived = Set(subtree.filter { Self.isDerivedStandardChild($0, in: subtree, aliases: aliases) }.map(\.nodeId))
        let copied = subtree.filter { !derived.contains($0.nodeId) }

        var idMap: [String: String] = [:]
        for original in copied where idMap[original.nodeId] == nil {
            idMap[original.nodeId] = generateNodeId(excluding: Set(idMap.values))
        }

        var copies: [EditableNode] = []
        for original in copied {
            let copy = original.duplicate()
            copy.nodeId = idMap[original.nodeId] ?? copy.nodeId
            if let parent = idMap[copy.parentNodeId] { copy.parentNodeId = parent }
            copy.references = copy.references.compactMap { ref in
                if derived.contains(ref.targetNodeId) { return nil }
                if let mapped = idMap[ref.targetNodeId] { ref.targetNodeId = mapped }
                return ref
            }
            copies.append(copy)
        }
        guard let root = copies.first else { return node.duplicate() }
        root.browseName = "\(node.browseName)_Copy"
        root.displayName = "\(node.displayName) (Copy)"

        // Placed only by a forward reference of its parent: give the copy the
        // inverse reference, so it is not left without a parent.
        let hasInverseParent = root.references.contains {
            !$0.isForward && NodeSetStandardIds.referenceNumericId($0.referenceType, aliases: aliases)
                .map { NodeSetStandardIds.hierarchicalReferenceIds.contains($0) } == true
        }
        if !hasInverseParent {
            for parent in nodes where parent.id != node.id {
                if let ref = parent.references.first(where: {
                    $0.isForward && $0.targetNodeId == node.nodeId
                        && NodeSetStandardIds.referenceNumericId($0.referenceType, aliases: aliases)
                            .map { NodeSetStandardIds.placementReferenceIds.contains($0) } == true
                }) {
                    root.references.append(EditableReference(referenceType: ref.referenceType,
                                                             isForward: false, targetNodeId: parent.nodeId))
                    break
                }
            }
        }

        nodes.append(contentsOf: copies)
        touch()
        return root
    }

    /// InputArguments/OutputArguments of a method, EnumStrings/EnumValues/
    /// OptionSetValues/encodings of a DataType: rebuilt by the exporter.
    private static func isDerivedStandardChild(_ child: EditableNode, in subtree: [EditableNode],
                                               aliases: [String: String]) -> Bool {
        let (ns, local) = NodeSetXML.splitBrowseName(child.browseName)
        guard ns == 0 else { return false }
        let ownerClass: EditableNodeClass
        switch local {
        case "InputArguments", "OutputArguments": ownerClass = .method
        case "EnumStrings", "EnumValues", "OptionSetValues", "Default Binary", "Default XML", "Default JSON":
            ownerClass = .dataType
        default: return false
        }
        var owners = child.references.filter { !$0.isForward }.map(\.targetNodeId)
        if !child.parentNodeId.isEmpty { owners.append(child.parentNodeId) }
        return subtree.contains { owner in
            owner.nodeClass == ownerClass && (owners.contains(owner.nodeId)
                || owner.references.contains { $0.isForward && $0.targetNodeId == child.nodeId })
        }
    }

    /// Next free `ns=<model>;i=N` id. Scans the current nodes, so ids assigned
    /// by editing a node in place (bypassing addNode) pull the counter as well;
    /// occupied ids are skipped as a safety net (e.g. at the UInt32 limit).
    func generateNodeId() -> String {
        generateNodeId(excluding: [])
    }

    private func generateNodeId(excluding reserved: Set<String>) -> String {
        let namespace = idNamespace
        var occupied = occupiedLocalNumericIds()
        occupied.formUnion(reserved.compactMap { Self.localNumericId(of: $0, namespace: namespace) })
        if let highest = occupied.max(), highest < Self.maxNumericId {
            nextNodeId = max(nextNodeId, highest + 1)
        }
        var candidate = max(nextNodeId, 1)
        while occupied.contains(candidate) && candidate < Self.maxNumericId {
            candidate += 1
        }
        nextNodeId = min(candidate + 1, Self.maxNumericId)
        return "ns=\(namespace);i=\(candidate)"
    }

    // Namespace Management

    func addNamespace(_ uri: String) {
        let index = namespaceUris.count
        namespaceUris.append(EditableNamespace(index: index, uri: uri))
        touch()
    }

    enum NamespaceRemovalResult: Equatable {
        case removed
        /// ns=0 and the model namespace cannot be removed.
        case protected
        /// Still used by `count` NodeIds, BrowseNames, references, data types or values.
        case inUse(count: Int)
    }

    /// Remove an unused namespace. Higher indices move down by one and every
    /// NodeId, BrowseName, reference, data type, alias and value in the set is
    /// rewritten accordingly, so nothing ends up pointing at the wrong namespace.
    @discardableResult
    func removeNamespace(at index: Int) -> NamespaceRemovalResult {
        let table = namespaceUris.sorted { $0.index < $1.index }
        guard index > 0, index != modelNamespaceIndex,
              let entry = table.first(where: { $0.index == index }) else { return .protected }
        let usage = namespaceUsageCount(index)
        guard usage == 0 else { return .inUse(count: usage) }

        var map: [Int: Int] = [:]
        for ns in table where ns.index != index {
            map[ns.index] = ns.index > index ? ns.index - 1 : ns.index
        }
        let remapper = NodeSetNamespaceRemapper(map: map)
        for node in nodes {
            remapper.apply(to: node, inlinedAliases: [:], aliases: aliases)
        }
        remapper.apply(to: aliases)

        namespaceUris.removeAll { $0.id == entry.id }
        for ns in namespaceUris {
            ns.index = map[ns.index] ?? ns.index
        }
        namespaceUris.sort { $0.index < $1.index }
        if modelNamespaceIndex > index { modelNamespaceIndex -= 1 }
        requiredModels.removeAll { $0.modelUri == entry.uri }
        touch()
        return .removed
    }

    /// Number of places that refer to namespace `index`.
    func namespaceUsageCount(_ index: Int) -> Int {
        let aliases = aliasMap
        func uses(_ nodeId: String) -> Bool {
            guard !nodeId.isEmpty else { return false }
            let resolved = aliases[nodeId] ?? nodeId
            return NodeSetStandardIds.namespaceIndex(ofNodeId: resolved) == index
                && NodeSetStandardIds.isNodeId(resolved)
        }
        let rawMarkers = ["ns=\(index);", "<NamespaceIndex>\(index)<", ":NamespaceIndex>\(index)<"]
        func rawUses(_ xml: String?) -> Bool {
            guard let xml else { return false }
            return rawMarkers.contains { xml.contains($0) }
        }

        var count = aliases.values.filter(uses).count
        for node in nodes {
            if uses(node.nodeId) { count += 1 }
            if uses(node.parentNodeId) { count += 1 }
            if Int(NodeSetXML.splitBrowseName(node.browseName).namespaceIndex) == index
                && node.browseName.contains(":") { count += 1 }
            if uses(node.dataType) { count += 1 }
            if uses(node.methodDeclarationId) { count += 1 }
            for ref in node.references {
                if uses(ref.referenceType) { count += 1 }
                if uses(ref.targetNodeId) { count += 1 }
            }
            for argument in node.inputArguments + node.outputArguments where uses(argument.dataType) {
                count += 1
            }
            for field in node.structureFields where uses(field.dataType) { count += 1 }
            if rawUses(node.rawValueXml) || rawUses(node.rawDefinitionXml)
                || node.rawElements.contains(where: { rawUses($0.xml) }) {
                count += 1
            }
            if !node.value.isEmpty, NodeSetNamespaceRemapper.valueUsesNamespace(node, index: index, aliases: self.aliases) {
                count += 1
            }
        }
        return count
    }
}

/// Parent/child relations of a node list, built once per operation (O(n)).
private struct HierarchyIndex {
    var byId: [String: EditableNode] = [:]
    /// parent NodeId → children it owns (Aggregates or ParentNodeId).
    var ownedChildren: [String: [String]] = [:]
    /// child NodeId → all hierarchical parents (except HasSubtype) and ParentNodeId.
    var parents: [String: Set<String>] = [:]

    init(nodes: [EditableNode], aliases: [String: String]) {
        for node in nodes where byId[node.nodeId] == nil { byId[node.nodeId] = node }
        func kind(_ referenceType: String) -> (hierarchical: Bool, owning: Bool) {
            guard let id = NodeSetStandardIds.referenceNumericId(referenceType, aliases: aliases) else {
                return (false, false)
            }
            return (NodeSetStandardIds.hierarchicalReferenceIds.contains(id) && id != 45,
                    NodeSetStandardIds.aggregatesReferenceIds.contains(id))
        }
        for node in nodes {
            if !node.parentNodeId.isEmpty {
                parents[node.nodeId, default: []].insert(node.parentNodeId)
                ownedChildren[node.parentNodeId, default: []].append(node.nodeId)
            }
            for ref in node.references {
                let (hierarchical, owning) = kind(ref.referenceType)
                guard hierarchical else { continue }
                let (parent, child) = ref.isForward ? (node.nodeId, ref.targetNodeId) : (ref.targetNodeId, node.nodeId)
                guard parent != child else { continue }
                parents[child, default: []].insert(parent)
                if owning { ownedChildren[parent, default: []].append(child) }
            }
        }
    }
}

// Editable Namespace

@MainActor
@Observable
final class EditableNamespace: Identifiable {
    let id: UUID
    var index: Int { didSet { noteNodeSetModelChange() } }
    var uri: String { didSet { noteNodeSetModelChange() } }

    init(id: UUID = UUID(), index: Int, uri: String) {
        self.id = id
        self.index = index
        self.uri = uri
    }
}

// Editable Alias

@MainActor
@Observable
final class EditableAlias: Identifiable {
    let id: UUID
    var name: String { didSet { noteNodeSetModelChange() } }
    var nodeId: String { didSet { noteNodeSetModelChange() } }

    init(id: UUID = UUID(), name: String, nodeId: String) {
        self.id = id
        self.name = name
        self.nodeId = nodeId
    }
}

// Editable Required Model

@MainActor
@Observable
final class EditableRequiredModel: Identifiable {
    let id: UUID
    var modelUri: String { didSet { noteNodeSetModelChange() } }
    var version: String? { didSet { noteNodeSetModelChange() } }
    var publicationDate: String? { didSet { noteNodeSetModelChange() } }
    /// Attributes without a dedicated field (XmlSchemaUri, …), re-exported unchanged.
    var extraAttributes: [NodeSetXMLAttribute] { didSet { noteNodeSetModelChange() } }

    init(id: UUID = UUID(), modelUri: String, version: String? = nil, publicationDate: String? = nil,
         extraAttributes: [NodeSetXMLAttribute] = []) {
        self.id = id
        self.modelUri = modelUri
        self.version = version
        self.publicationDate = publicationDate
        self.extraAttributes = extraAttributes
    }
}

// Editable Node

@MainActor
@Observable
final class EditableNode: Identifiable {
    let id: UUID
    var nodeId: String { didSet { noteNodeSetModelChange() } }
    var browseName: String { didSet { noteNodeSetModelChange() } }
    var displayName: String { didSet { noteNodeSetModelChange() } }
    var nodeDescription: String { didSet { noteNodeSetModelChange() } }
    var nodeClass: EditableNodeClass { didSet { noteNodeSetModelChange() } }
    var parentNodeId: String { didSet { noteNodeSetModelChange() } }
    var dataType: String { didSet { noteNodeSetModelChange() } }
    var value: String { didSet { noteNodeSetModelChange() } }
    /// For ValueRank -2/-3 (Any / ScalarOrOneDimension): whether `value` is a
    /// list. Ranks >= 0 are always arrays, -1 is always scalar.
    var valueIsArray: Bool = false { didSet { noteNodeSetModelChange() } }
    var accessLevel: UInt8 { didSet { noteNodeSetModelChange() } }
    var userAccessLevel: UInt8 { didSet { noteNodeSetModelChange() } }
    var valueRank: Int { didSet { noteNodeSetModelChange() } }
    var arrayDimensions: String { didSet { noteNodeSetModelChange() } }
    var isAbstract: Bool { didSet { noteNodeSetModelChange() } }
    var symmetric: Bool { didSet { noteNodeSetModelChange() } }
    var inverseName: String { didSet { noteNodeSetModelChange() } }
    var references: [EditableReference] { didSet { noteNodeSetModelChange() } }
    var writeMask: UInt32 { didSet { noteNodeSetModelChange() } }
    var userWriteMask: UInt32 { didSet { noteNodeSetModelChange() } }

    // Object/View: EventNotifier bitmask (SubscribeToEvents=1, HistoryRead=4, HistoryWrite=8)
    var eventNotifier: UInt8 = 0 { didSet { noteNodeSetModelChange() } }
    // Variable: Historizing + MinimumSamplingInterval (ms; -1 = indeterminate)
    var historizing: Bool = false { didSet { noteNodeSetModelChange() } }
    var minimumSamplingInterval: Double = 0 { didSet { noteNodeSetModelChange() } }

    // For methods
    var inputArguments: [EditableArgument] { didSet { noteNodeSetModelChange() } }
    var outputArguments: [EditableArgument] { didSet { noteNodeSetModelChange() } }

    // Modeling rule (HasModellingRule reference is auto-emitted on export)
    var modellingRule: NodeSetModellingRule? { didSet { noteNodeSetModelChange() } }

    // For DataType nodes — structured types (UA Part 6 §F.7)
    var structureFields: [StructureField] = [] { didSet { noteNodeSetModelChange() } }
    var isUnion: Bool = false { didSet { noteNodeSetModelChange() } }

    // For DataType nodes — enumerations and OptionSets. For an OptionSet
    // (`isOptionSet`) each entry's value is the bit position, not a mask.
    var enumValues: [EnumValueEntry] = [] { didSet { noteNodeSetModelChange() } }
    var isOptionSet: Bool = false { didSet { noteNodeSetModelChange() } }

    // Further NodeSet content the editor shows only partially; kept so an
    // import → export round trip does not lose it.
    var displayNameLocale: String = "" { didSet { noteNodeSetModelChange() } }
    var descriptionLocale: String = "" { didSet { noteNodeSetModelChange() } }
    var additionalDisplayNames: [NodeSetLocalizedEntry] = [] { didSet { noteNodeSetModelChange() } }
    var additionalDescriptions: [NodeSetLocalizedEntry] = [] { didSet { noteNodeSetModelChange() } }
    var symbolicName: String = "" { didSet { noteNodeSetModelChange() } }
    /// "" = Released (the default); otherwise "Draft" or "Deprecated".
    var releaseStatus: String = "" { didSet { noteNodeSetModelChange() } }
    var methodDeclarationId: String = "" { didSet { noteNodeSetModelChange() } }
    var extraAttributes: [NodeSetXMLAttribute] = [] { didSet { noteNodeSetModelChange() } }
    var rawElements: [NodeSetRawElement] = [] { didSet { noteNodeSetModelChange() } }
    var rawValueXml: String? { didSet { noteNodeSetModelChange() } }
    var rawValueBasis: NodeSetRawValueBasis? { didSet { noteNodeSetModelChange() } }
    var rawDefinitionXml: String? { didSet { noteNodeSetModelChange() } }
    var rawDefinitionBasis: NodeSetRawDefinitionBasis? { didSet { noteNodeSetModelChange() } }

    init(
        id: UUID = UUID(),
        nodeId: String = "",
        browseName: String = "",
        displayName: String = "",
        nodeClass: EditableNodeClass = .object
    ) {
        self.id = id
        self.nodeId = nodeId
        self.browseName = browseName
        self.displayName = displayName
        self.nodeDescription = ""
        self.nodeClass = nodeClass
        self.parentNodeId = ""
        self.dataType = ""
        self.value = ""
        self.accessLevel = 1
        self.userAccessLevel = 1
        self.valueRank = -1
        self.arrayDimensions = ""
        self.isAbstract = false
        self.symmetric = false
        self.inverseName = ""
        self.references = []
        self.writeMask = 0
        self.userWriteMask = 0
        self.inputArguments = []
        self.outputArguments = []
    }

    /// Map every parsed attribute, element and value (see `NodeSetParser.UANode`).
    init(from parsed: NodeSetParser.UANode) {
        self.id = UUID()
        self.nodeId = parsed.nodeId
        self.browseName = parsed.browseName
        self.displayName = parsed.displayName
        self.nodeDescription = parsed.description ?? ""
        self.nodeClass = EditableNodeClass(from: parsed.nodeClass)
        self.parentNodeId = parsed.parentNodeId ?? ""
        self.dataType = parsed.dataType ?? ""
        self.value = parsed.value ?? ""
        self.valueIsArray = parsed.valueIsArray
        self.accessLevel = parsed.accessLevel ?? 1
        self.userAccessLevel = parsed.userAccessLevel ?? parsed.accessLevel ?? 1
        self.valueRank = parsed.valueRank ?? -1
        self.arrayDimensions = parsed.arrayDimensions ?? ""
        self.isAbstract = parsed.isAbstract
        self.symmetric = parsed.symmetric ?? false
        self.inverseName = parsed.inverseName ?? ""
        self.references = parsed.references.map { EditableReference(from: $0) }
        self.writeMask = parsed.writeMask ?? 0
        self.userWriteMask = parsed.userWriteMask ?? 0
        self.inputArguments = parsed.inputArguments.map { EditableNode.makeArgument(from: $0) }
        self.outputArguments = parsed.outputArguments.map { EditableNode.makeArgument(from: $0) }
        self.historizing = parsed.historizing
        if let interval = parsed.minimumSamplingInterval { self.minimumSamplingInterval = interval }
        if let notifier = parsed.eventNotifier { self.eventNotifier = notifier }
        self.structureFields = parsed.structureFields.map {
            StructureField(name: $0.name, dataType: $0.dataType, valueRank: $0.valueRank,
                           arrayDimensions: $0.arrayDimensions, isOptional: $0.isOptional,
                           fieldDescription: $0.description)
        }
        self.enumValues = parsed.enumValues.map {
            EnumValueEntry(name: $0.name, value: $0.value, valueDescription: $0.description)
        }
        self.isUnion = parsed.isUnion
        self.isOptionSet = parsed.isOptionSet
        self.displayNameLocale = parsed.displayNames.first?.locale ?? ""
        self.descriptionLocale = parsed.descriptions.first?.locale ?? ""
        self.additionalDisplayNames = Array(parsed.displayNames.dropFirst())
        self.additionalDescriptions = Array(parsed.descriptions.dropFirst())
        self.symbolicName = parsed.symbolicName ?? ""
        self.releaseStatus = parsed.releaseStatus ?? ""
        self.methodDeclarationId = parsed.methodDeclarationId ?? ""
        self.extraAttributes = parsed.extraAttributes
        self.rawElements = parsed.rawElements
        if let raw = parsed.rawValueXml {
            self.rawValueXml = raw
            self.rawValueBasis = NodeSetRawValueBasis(value: value, dataType: dataType,
                                                      valueRank: valueRank, valueIsArray: valueIsArray)
        }
        if let raw = parsed.rawDefinitionXml {
            self.rawDefinitionXml = raw
            self.rawDefinitionBasis = NodeSetRawDefinitionBasis(structureFields: structureFields,
                                                                enumValues: enumValues,
                                                                isUnion: isUnion, isOptionSet: isOptionSet)
        }
    }

    private static func makeArgument(from a: NodeSetParser.ParsedArgument) -> EditableArgument {
        let dt = a.dataType.isEmpty ? "String" : OPCUADataTypeRegistry.normalize(a.dataType)
        let arg = EditableArgument(name: a.name, dataType: dt, valueRank: a.valueRank)
        arg.description = a.description
        arg.arrayDimensions = a.arrayDimensions
        return arg
    }

    /// Single source for the modelling rule: the first forward HasModellingRule
    /// reference to a standard rule becomes `modellingRule` and is removed from
    /// `references` (the exporter writes it back). Unknown rules stay as references.
    func adoptModellingRule(aliases: [String: String]) {
        var adopted: NodeSetModellingRule?
        var keep: [EditableReference] = []
        for ref in references {
            if ref.isForward, NodeSetStandardIds.isReferenceType(ref.referenceType, 37, aliases: aliases),
               let ns0 = NodeSetStandardIds.ns0NumericId(NodeSetStandardIds.resolve(ref.targetNodeId, aliases: aliases)),
               let rule = NodeSetModellingRule(ns0Id: ns0) {
                if adopted == nil { adopted = rule }
                continue
            }
            keep.append(ref)
        }
        guard let adopted else { return }
        modellingRule = adopted
        references = keep
    }

    /// Copy of all state with a new identity (same NodeId; callers assign one).
    func duplicate() -> EditableNode {
        let copy = EditableNode()
        var state = snapshot()
        state.id = copy.id
        state.references = state.references.map {
            ReferenceSnapshot(referenceType: $0.referenceType, isForward: $0.isForward,
                              targetNodeId: $0.targetNodeId)
        }
        state.inputArguments = state.inputArguments.map { var a = $0; a.id = UUID(); return a }
        state.outputArguments = state.outputArguments.map { var a = $0; a.id = UUID(); return a }
        copy.apply(state)
        return copy
    }

    func addReference(_ ref: EditableReference) {
        references.append(ref)
    }

    func removeReference(_ ref: EditableReference) {
        references.removeAll { $0.id == ref.id }
    }
}

// Modeling Rule

/// Standard OPC UA modeling rules (UA Part 3 §6.4.4). When set on an
/// EditableNode, the exporter automatically emits a `HasModellingRule`
/// reference to the appropriate well-known NodeId in namespace 0.
nonisolated enum NodeSetModellingRule: String, CaseIterable, Identifiable, Codable, Sendable {
    case mandatory             // i=78
    case optional              // i=80
    case mandatoryPlaceholder  // i=11508
    case optionalPlaceholder   // i=11509
    case exposesItsArray       // i=83

    var id: String { rawValue }

    init?(ns0Id: UInt32) {
        guard let rule = Self.allCases.first(where: { $0.nodeIdValue == ns0Id }) else { return nil }
        self = rule
    }

    var nodeIdValue: UInt32 {
        switch self {
        case .mandatory:             return 78
        case .optional:              return 80
        case .mandatoryPlaceholder:  return 11508
        case .optionalPlaceholder:   return 11509
        case .exposesItsArray:       return 83
        }
    }

    var displayName: String {
        switch self {
        case .mandatory:             return "Mandatory"
        case .optional:              return "Optional"
        case .mandatoryPlaceholder:  return "Mandatory Placeholder"
        case .optionalPlaceholder:   return "Optional Placeholder"
        case .exposesItsArray:       return "Exposes Its Array"
        }
    }
}

// Structure & Enum Definitions

/// One field of a StructuredDataType (UA Part 6 §F.7 Definition/Field).
nonisolated struct StructureField: Identifiable, Codable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var dataType: String            // Alias or "ns=N;i=NNN"
    var valueRank: Int = -1
    var arrayDimensions: String = ""
    var isOptional: Bool = false
    var fieldDescription: String = ""
}

/// One value of an Enumeration DataType (for an OptionSet: the bit position).
nonisolated struct EnumValueEntry: Identifiable, Codable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var value: Int64
    var valueDescription: String = ""
}

// Editable Node Class

nonisolated enum EditableNodeClass: String, CaseIterable, Identifiable, Sendable {
    case object = "Object"
    case variable = "Variable"
    case method = "Method"
    case objectType = "ObjectType"
    case variableType = "VariableType"
    case referenceType = "ReferenceType"
    case dataType = "DataType"
    case view = "View"

    var id: String { rawValue }

    var xmlElementName: String {
        "UA\(rawValue)"
    }

    /// The address space browser's node class; icons and colors come from
    /// there so a node class looks the same on every screen.
    var opcNodeClass: OPCUANodeClass {
        switch self {
        case .object: return .object
        case .variable: return .variable
        case .method: return .method
        case .objectType: return .objectType
        case .variableType: return .variableType
        case .referenceType: return .referenceType
        case .dataType: return .dataType
        case .view: return .view
        }
    }

    var iconName: String { opcNodeClass.iconName }

    var color: Color { opcNodeClass.iconColor }

    /// Icon and color for a node class name as written in NodeSet XML
    /// ("ObjectType", "Variable", ...); unknown names get a neutral symbol.
    static func style(forXMLName name: String) -> (icon: String, color: Color) {
        guard let nodeClass = EditableNodeClass(rawValue: name) else { return ("questionmark.circle", .gray) }
        return (nodeClass.iconName, nodeClass.color)
    }

    init(from string: String) {
        switch string.lowercased() {
        case "object": self = .object
        case "variable": self = .variable
        case "method": self = .method
        case "objecttype": self = .objectType
        case "variabletype": self = .variableType
        case "referencetype": self = .referenceType
        case "datatype": self = .dataType
        case "view": self = .view
        default: self = .object
        }
    }
}

// Editable Reference

@MainActor
@Observable
final class EditableReference: Identifiable {
    let id: UUID
    var referenceType: String { didSet { noteNodeSetModelChange() } }
    var isForward: Bool { didSet { noteNodeSetModelChange() } }
    var targetNodeId: String { didSet { noteNodeSetModelChange() } }

    init(id: UUID = UUID(), referenceType: String = "HasComponent", isForward: Bool = true,
         targetNodeId: String = "") {
        self.id = id
        self.referenceType = referenceType
        self.isForward = isForward
        self.targetNodeId = targetNodeId
    }

    init(from parsed: NodeSetParser.UAReference) {
        self.id = UUID()
        self.referenceType = parsed.referenceType
        self.isForward = parsed.isForward
        self.targetNodeId = parsed.targetNodeId
    }

    func duplicate() -> EditableReference {
        EditableReference(
            referenceType: referenceType,
            isForward: isForward,
            targetNodeId: targetNodeId
        )
    }
}

// Editable Argument (for Methods)

@MainActor
@Observable
final class EditableArgument: Identifiable {
    let id: UUID
    var name: String { didSet { noteNodeSetModelChange() } }
    var dataType: String { didSet { noteNodeSetModelChange() } }
    var valueRank: Int { didSet { noteNodeSetModelChange() } }
    var arrayDimensions: String { didSet { noteNodeSetModelChange() } }
    var description: String { didSet { noteNodeSetModelChange() } }

    init(id: UUID = UUID(), name: String = "", dataType: String = "String", valueRank: Int = -1,
         description: String = "") {
        self.id = id
        self.name = name
        self.dataType = dataType
        self.valueRank = valueRank
        self.arrayDimensions = ""
        self.description = description
    }

    func duplicate() -> EditableArgument {
        let copy = EditableArgument(name: name, dataType: dataType, valueRank: valueRank)
        copy.arrayDimensions = arrayDimensions
        copy.description = description
        return copy
    }
}

// Common Data Types

nonisolated struct OPCUADataTypes {
    static let basicTypes = [
        "Boolean", "SByte", "Byte", "Int16", "UInt16", "Int32", "UInt32",
        "Int64", "UInt64", "Float", "Double", "String", "DateTime",
        "Guid", "ByteString", "XmlElement", "NodeId", "ExpandedNodeId",
        "StatusCode", "QualifiedName", "LocalizedText", "ExtensionObject",
        "DataValue", "Variant", "DiagnosticInfo"
    ]

    static let referenceTypes = [
        "References", "NonHierarchicalReferences", "HierarchicalReferences",
        "HasChild", "Organizes", "HasEventSource", "HasModellingRule",
        "HasEncoding", "HasDescription", "HasTypeDefinition", "GeneratesEvent",
        "Aggregates", "HasSubtype", "HasProperty", "HasComponent",
        "HasNotifier", "HasOrderedComponent", "FromState", "ToState",
        "HasCause", "HasEffect", "HasHistoricalConfiguration"
    ]

    static let modellingRules = [
        "ns=0;i=78",     // Mandatory
        "ns=0;i=80",     // Optional
        "ns=0;i=11508",  // MandatoryPlaceholder
        "ns=0;i=11509",  // OptionalPlaceholder
        "ns=0;i=83"      // ExposesItsArray
    ]

    static let accessLevels: [(String, UInt8)] = [
        ("None", 0),
        ("CurrentRead", 1),
        ("CurrentWrite", 2),
        ("CurrentReadWrite", 3),
        ("HistoryRead", 4),
        ("HistoryWrite", 8),
        ("SemanticChange", 16),
        ("StatusWrite", 32),
        ("TimestampWrite", 64)
    ]
}
