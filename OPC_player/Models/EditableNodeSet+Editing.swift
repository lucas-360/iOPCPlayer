//
//  EditableNodeSet+Editing.swift
//  OPC_player
//
//  Editing helpers shared by the classic and the Professional NodeSet
//  editor: supertype / type definition as references, access bits that keep
//  UserAccessLevel consistent, renames that keep BrowseNames and references
//  in step, unique default names and "referenced by" lookups.
//  Author: Lucas Abdulwahed
//

import Foundation

// NodeId comparison

nonisolated enum NodeSetNodeIds {
    /// Same NodeId, also across spellings ("i=58" / "ns=0;i=58").
    static func same(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        guard let a = OPCUANodeId.parse(lhs.trimmingCharacters(in: .whitespaces)),
              let b = OPCUANodeId.parse(rhs.trimmingCharacters(in: .whitespaces)) else { return false }
        return a == b
    }

    /// `name` with a numeric suffix so it differs from all `existing` names
    /// ("NewObject", "NewObject2", "NewObject3", …).
    static func uniqueName(_ name: String, existing: Set<String>) -> String {
        guard existing.contains(name) else { return name }
        var counter = 2
        while existing.contains("\(name)\(counter)") { counter += 1 }
        return "\(name)\(counter)"
    }
}

// Node: type relations as references

extension EditableNode {

    /// Target of the first inverse HasSubtype reference (the supertype of a
    /// type node), "" if none. Setting it rewrites that reference (or adds
    /// one), so the exported HasSubtype follows the editor's picker.
    func supertypeId(aliases: [String: String] = [:]) -> String {
        references.first { !$0.isForward && NodeSetStandardIds.isReferenceType($0.referenceType, 45, aliases: aliases) }?
            .targetNodeId ?? ""
    }

    func setSupertype(_ nodeId: String, aliases: [String: String] = [:]) {
        setReferenceTarget(nodeId, referenceId: 45, name: "HasSubtype", isForward: false, aliases: aliases)
    }

    /// Target of the first forward HasTypeDefinition reference, "" if none.
    func typeDefinitionId(aliases: [String: String] = [:]) -> String {
        references.first { $0.isForward && NodeSetStandardIds.isReferenceType($0.referenceType, 40, aliases: aliases) }?
            .targetNodeId ?? ""
    }

    func setTypeDefinition(_ nodeId: String, aliases: [String: String] = [:]) {
        setReferenceTarget(nodeId, referenceId: 40, name: "HasTypeDefinition", isForward: true, aliases: aliases)
    }

    /// Change the target of the first reference of that kind (no duplicates);
    /// an empty target removes it.
    private func setReferenceTarget(_ nodeId: String, referenceId: UInt32, name: String, isForward: Bool,
                                    aliases: [String: String]) {
        let target = nodeId.trimmingCharacters(in: .whitespaces)
        if let existing = references.first(where: {
            $0.isForward == isForward && NodeSetStandardIds.isReferenceType($0.referenceType, referenceId, aliases: aliases)
        }) {
            if target.isEmpty {
                removeReference(existing)
            } else if existing.targetNodeId != target {
                existing.targetNodeId = target
            }
        } else if !target.isEmpty {
            references.append(EditableReference(referenceType: name, isForward: isForward, targetNodeId: target))
        }
    }

    /// The node the hierarchy places this node under: ParentNodeId, else the
    /// target of an inverse hierarchical reference (HasSubtype excluded).
    func hierarchyParentId(aliases: [String: String] = [:]) -> String {
        if !parentNodeId.isEmpty { return parentNodeId }
        return references.first {
            !$0.isForward && NodeSetStandardIds.referenceNumericId($0.referenceType, aliases: aliases)
                .map { NodeSetStandardIds.placementReferenceIds.contains($0) } == true
        }?.targetNodeId ?? ""
    }

    // Access level

    /// Set or clear an AccessLevel bit. UserAccessLevel follows when it
    /// mirrored AccessLevel before (the usual case); a deliberately narrower
    /// UserAccessLevel (imported files) is kept, but never wider than
    /// AccessLevel (UA Part 3: the user level is a subset).
    func setAccessBit(_ bit: UInt8, _ on: Bool) {
        let tracked = userAccessLevel == accessLevel
        accessLevel = on ? accessLevel | bit : accessLevel & ~bit
        if tracked {
            userAccessLevel = accessLevel
        } else if userAccessLevel & ~accessLevel != 0 {
            userAccessLevel &= accessLevel
        }
    }

    // Renaming

    /// Change the DisplayName. The BrowseName follows as long as it was
    /// derived from the DisplayName (same text without spaces, or a default
    /// "New…" name); a BrowseName the user or an import set is kept. The
    /// namespace prefix is kept.
    func rename(displayName newName: String) {
        let oldName = displayName
        displayName = newName
        let (namespace, local) = NodeSetXML.splitBrowseName(browseName)
        guard !local.isEmpty, local == Self.browseNameText(oldName),
              !newName.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let newLocal = Self.browseNameText(newName)
        let hasPrefix = browseName.firstIndex(of: ":").map { UInt16(browseName[..<$0]) != nil } ?? false
        browseName = hasPrefix ? "\(namespace):\(newLocal)" : newLocal
    }

    /// BrowseName text of a display name: the name without spaces.
    static func browseNameText(_ displayName: String) -> String {
        displayName.replacingOccurrences(of: " ", with: "")
    }
}

// NodeSet: renames and usages

/// A place that refers to a NodeId.
struct NodeSetNodeUsage: Identifiable, Hashable {
    enum Kind: String, Hashable {
        case reference, parent, dataType, argument, structureField, alias, methodDeclaration, referenceType
    }
    let id = UUID()
    /// NodeId of the node that holds the reference ("" for an alias).
    let sourceNodeId: String
    let sourceName: String
    let kind: Kind
    /// Reference type for `.reference`, alias name for `.alias`.
    let detail: String
}

extension EditableNodeSet {

    /// Every place in the set that refers to `nodeId` (except the node itself).
    func usages(of nodeId: String) -> [NodeSetNodeUsage] {
        guard !nodeId.isEmpty else { return [] }
        var result: [NodeSetNodeUsage] = []
        for alias in aliases where NodeSetNodeIds.same(alias.nodeId, nodeId) {
            result.append(NodeSetNodeUsage(sourceNodeId: "", sourceName: alias.name, kind: .alias, detail: alias.name))
        }
        for node in nodes {
            let name = node.displayName.isEmpty ? node.browseName : node.displayName
            func add(_ kind: NodeSetNodeUsage.Kind, _ detail: String = "") {
                result.append(NodeSetNodeUsage(sourceNodeId: node.nodeId, sourceName: name, kind: kind, detail: detail))
            }
            for ref in node.references {
                if NodeSetNodeIds.same(ref.targetNodeId, nodeId) { add(.reference, ref.referenceType) }
                if NodeSetNodeIds.same(ref.referenceType, nodeId) { add(.referenceType, ref.referenceType) }
            }
            if !node.parentNodeId.isEmpty, NodeSetNodeIds.same(node.parentNodeId, nodeId) { add(.parent) }
            if !node.dataType.isEmpty, NodeSetNodeIds.same(node.dataType, nodeId) { add(.dataType) }
            if (node.inputArguments + node.outputArguments).contains(where: { NodeSetNodeIds.same($0.dataType, nodeId) }) {
                add(.argument)
            }
            if node.structureFields.contains(where: { NodeSetNodeIds.same($0.dataType, nodeId) }) { add(.structureField) }
            if !node.methodDeclarationId.isEmpty, NodeSetNodeIds.same(node.methodDeclarationId, nodeId) {
                add(.methodDeclaration)
            }
        }
        return result
    }

    /// Change a NodeId and every reference to it (references, reference
    /// types, ParentNodeId, DataTypes of nodes, arguments and fields,
    /// aliases, MethodDeclarationId). Returns the number of updated uses.
    @discardableResult
    func renameNodeId(from old: String, to new: String) -> Int {
        guard !old.isEmpty, !new.isEmpty, old != new else { return 0 }
        var count = 0
        func replaced(_ value: String) -> String? {
            guard !value.isEmpty, NodeSetNodeIds.same(value, old) else { return nil }
            count += 1
            return new
        }
        for alias in aliases {
            if let value = replaced(alias.nodeId) { alias.nodeId = value }
        }
        for node in nodes {
            if node.nodeId == old {
                node.nodeId = new
                continue
            }
            for ref in node.references {
                if let value = replaced(ref.targetNodeId) { ref.targetNodeId = value }
                if let value = replaced(ref.referenceType) { ref.referenceType = value }
            }
            if let value = replaced(node.parentNodeId) { node.parentNodeId = value }
            if let value = replaced(node.dataType) { node.dataType = value }
            if let value = replaced(node.methodDeclarationId) { node.methodDeclarationId = value }
            for argument in node.inputArguments + node.outputArguments {
                if let value = replaced(argument.dataType) { argument.dataType = value }
            }
            if node.structureFields.contains(where: { NodeSetNodeIds.same($0.dataType, old) }) {
                node.structureFields = node.structureFields.map { field in
                    var field = field
                    if let value = replaced(field.dataType) { field.dataType = value }
                    return field
                }
            }
        }
        noteAssignedNodeId(new)
        touch()
        return count
    }

    /// BrowseName `<model ns>:<base>` that no node of the set uses yet.
    func uniqueBrowseName(_ base: String) -> String {
        let existing = Set(nodes.map { NodeSetXML.localBrowseName($0.browseName) })
        return "\(idNamespace):\(NodeSetNodeIds.uniqueName(base, existing: existing))"
    }

    /// Value of the set without the edit timestamp, compared to decide
    /// whether there are unsaved changes.
    func contentSignature() -> NodeSetSnapshot {
        var state = snapshot()
        state.modifiedAt = .distantPast
        return state
    }
}
