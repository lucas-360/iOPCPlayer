//
//  NodeSetPlacement.swift
//  OPC_player
//
//  Where an instance node hangs in the address space, derived once from the
//  model's references. Shared by the NodeSet exporter and the C++ generator
//  so both place a node exactly like the simulation server's planner
//  (SimModelPlanner.placement) does.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

/// Placement rules, in this order:
/// 1. the modeled ParentNodeId (with the reference that links it, else
///    HasProperty for a PropertyType variable and HasComponent otherwise),
/// 2. the preferred inverse hierarchical reference (owning ones first),
/// 3. a parent's forward hierarchical reference,
/// 4. no parent for an Object/Variable that is only referenced
///    non-hierarchically (DataType encodings and the like),
/// 5. below Objects (`fallbackPlacement`: Organizes, HasComponent for Methods).
/// HasSubtype never places an instance, and types are placed by their
/// supertype elsewhere. Not thread-safe (caches); one per export run.
nonisolated final class NodeSetPlacement {

    nonisolated enum Resolution: Equatable {
        /// Parent and reference type as written in the model (aliases and
        /// names allowed; resolve them when emitting NodeIds).
        case placed(parentId: String, referenceType: String, source: Source)
        /// Attached only by non-hierarchical references.
        case outsideHierarchy
        /// Nothing places the node: see `fallbackPlacement(for:)`.
        case objectsFallback

        var parentId: String? {
            if case .placed(let parent, _, _) = self { return parent }
            return nil
        }

        var referenceType: String? {
            if case .placed(_, let type, _) = self { return type }
            return nil
        }
    }

    nonisolated enum Source: Equatable {
        case parentNodeId, inverseReference, forwardReference
    }

    static let objectsFolderId = "i=85"
    static let organizesId = "i=35"
    static let viewsFolderId = "i=87"
    static let hasComponentId = "i=47"

    /// Parent and reference for `.objectsFallback`: Views go to the Views
    /// folder, Methods below Objects with HasComponent (Call only accepts a
    /// method its object references with HasComponent), the rest below
    /// Objects with Organizes.
    static func fallbackPlacement(for nodeClass: EditableNodeClass)
        -> (parentId: String, referenceType: String) {
        switch nodeClass {
        case .view: (viewsFolderId, organizesId)
        case .method: (objectsFolderId, hasComponentId)
        default: (objectsFolderId, organizesId)
        }
    }

    /// Preference among inverse hierarchical references, as in the planner:
    /// owning references first, Organizes and the generic ones last.
    private static let preference: [UInt32] = [47, 46, 49, 17604, 24136, 25263, 25264, 25265, 35, 36, 48]

    private let nodesById: [String: NodeSnapshot]
    private let aliases: [String: String]
    /// child NodeId → (parent NodeId, reference type) from parents' forward references.
    private var forwardParents: [String: (parentId: String, referenceType: String)] = [:]
    private var referenceIdCache: [String: UInt32?] = [:]
    private var hierarchicalCache: [String: Bool] = [:]
    private var resolutionCache: [String: Resolution] = [:]

    init(nodes: [NodeSnapshot], nodesById: [String: NodeSnapshot], aliases: [String: String]) {
        self.nodesById = nodesById
        self.aliases = aliases
        for parent in nodes {
            for ref in parent.references where ref.isForward && isPlacementReference(ref.referenceType) {
                let child = ref.targetNodeId.trimmingCharacters(in: .whitespaces)
                if forwardParents[child] == nil {
                    forwardParents[child] = (parent.nodeId, ref.referenceType)
                }
            }
        }
    }

    // Placement

    func resolution(of node: NodeSnapshot) -> Resolution {
        if let cached = resolutionCache[node.nodeId] { return cached }
        let result = resolve(node)
        resolutionCache[node.nodeId] = result
        return result
    }

    private func resolve(_ node: NodeSnapshot) -> Resolution {
        let inverse = node.references.filter {
            !$0.isForward && isPlacementReference($0.referenceType)
                && !$0.targetNodeId.trimmingCharacters(in: .whitespaces).isEmpty
        }
        let forward = forwardParents[node.nodeId]
        let parent = node.parentNodeId.trimmingCharacters(in: .whitespaces)

        if !parent.isEmpty {
            if let match = preferred(inverse.filter { $0.targetNodeId == parent }) {
                return .placed(parentId: parent, referenceType: match.referenceType, source: .parentNodeId)
            }
            if let forward, forward.parentId == parent {
                return .placed(parentId: parent, referenceType: forward.referenceType, source: .parentNodeId)
            }
            return .placed(parentId: parent, referenceType: defaultReference(for: node), source: .parentNodeId)
        }
        if let match = preferred(inverse) {
            return .placed(parentId: match.targetNodeId, referenceType: match.referenceType, source: .inverseReference)
        }
        if let forward {
            return .placed(parentId: forward.parentId, referenceType: forward.referenceType, source: .forwardReference)
        }
        if isOutsideHierarchy(node) { return .outsideHierarchy }
        return .objectsFallback
    }

    private func preferred(_ candidates: [ReferenceSnapshot]) -> ReferenceSnapshot? {
        candidates.enumerated().min { lhs, rhs in
            let a = rank(lhs.element.referenceType), b = rank(rhs.element.referenceType)
            return a != b ? a < b : lhs.offset < rhs.offset
        }?.element
    }

    private func rank(_ referenceType: String) -> Int {
        if let id = referenceNumericId(referenceType), let index = Self.preference.firstIndex(of: id) { return index }
        return Self.preference.count   // custom or rarer hierarchical types
    }

    /// HasProperty below a PropertyType variable, else HasComponent.
    func defaultReference(for node: NodeSnapshot) -> String {
        let typeDefinition = typeDefinitionId(of: node).flatMap(NodeSetStandardIds.ns0NumericId)
        return node.nodeClass == .variable && typeDefinition == 68 ? "i=46" : "i=47"
    }

    /// Objects and Variables that are only referenced non-hierarchically
    /// (an inverse HasEncoding, a DataTypeEncodingType definition, or any
    /// other inverse non-hierarchical reference) stay outside the hierarchy.
    func isOutsideHierarchy(_ node: NodeSnapshot) -> Bool {
        guard node.nodeClass == .object || node.nodeClass == .variable else { return false }
        if typeDefinitionId(of: node).flatMap(NodeSetStandardIds.ns0NumericId) == 76 { return true }
        return node.references.contains { ref in
            guard !ref.isForward else { return false }
            if let id = referenceNumericId(ref.referenceType) {
                return id != 45 && !NodeSetStandardIds.hierarchicalReferenceIds.contains(id)
            }
            return !isHierarchicalCustomReference(NodeSetStandardIds.resolve(ref.referenceType, aliases: aliases))
        }
    }

    // Reference types

    func referenceNumericId(_ referenceType: String) -> UInt32? {
        if let cached = referenceIdCache[referenceType] { return cached }
        let id = NodeSetStandardIds.referenceNumericId(referenceType, aliases: aliases)
        referenceIdCache[referenceType] = id
        return id
    }

    /// Reference types usable to attach a node to its parent: non-abstract
    /// hierarchical ns=0 types (open62541 rejects HasEncoding etc. as parent
    /// reference), and custom types whose supertype chain reaches one.
    func isPlacementReference(_ referenceType: String) -> Bool {
        if let id = referenceNumericId(referenceType) {
            return NodeSetStandardIds.placementReferenceIds.contains(id)
        }
        return isHierarchicalCustomReference(NodeSetStandardIds.resolve(referenceType, aliases: aliases))
    }

    /// Custom reference type: follows HasSubtype to an ns=0 type. A type that
    /// is not part of this set (another model) is accepted as hierarchical.
    func isHierarchicalCustomReference(_ nodeId: String) -> Bool {
        if let cached = hierarchicalCache[nodeId] { return cached }
        var current = nodeId
        var visited = Set<String>()
        var result = true
        while visited.insert(current).inserted {
            if let id = NodeSetStandardIds.ns0NumericId(current) {
                result = NodeSetStandardIds.hierarchicalReferenceIds.contains(id)
                break
            }
            guard let node = nodesById[current], node.nodeClass == .referenceType,
                  let supertype = supertypeId(of: node) else { break }
            current = NodeSetStandardIds.resolve(supertype, aliases: aliases)
        }
        hierarchicalCache[nodeId] = result
        return result
    }

    func supertypeId(of node: NodeSnapshot) -> String? {
        node.references.first { !$0.isForward && referenceNumericId($0.referenceType) == 45 }?.targetNodeId
    }

    func typeDefinitionId(of node: NodeSnapshot) -> String? {
        node.references.first { $0.isForward && referenceNumericId($0.referenceType) == 40 }?.targetNodeId
    }
}
