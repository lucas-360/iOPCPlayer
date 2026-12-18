//
//  NodeSetNamespaceRemapper.swift
//  OPC_player
//
//  Rewrites namespace indices of editable nodes when namespaces are merged
//  (Professional Editor import) or removed (NodeSet editor).
//  Author: Lucas Abdulwahed
//

import Foundation

/// Rewrites namespace indices: "ns=k;…" NodeIds, "k:Name" BrowseNames, data
/// types, references, arguments, structure fields, aliases and NodeId /
/// QualifiedName values. Indices missing from `map` stay unchanged.
struct NodeSetNamespaceRemapper {
    let map: [Int: Int]

    /// True when no index changes.
    var isIdentity: Bool { map.allSatisfy { $0.key == $0.value } }

    func nodeId(_ raw: String) -> String {
        guard raw.hasPrefix("ns="), let semi = raw.firstIndex(of: ";"),
              let ns = Int(raw[raw.index(raw.startIndex, offsetBy: 3)..<semi]),
              let target = map[ns], target != ns else { return raw }
        let rest = raw[raw.index(after: semi)...]
        return target == 0 ? String(rest) : "ns=\(target);\(rest)"
    }

    func qualifiedName(_ raw: String) -> String {
        guard let colon = raw.firstIndex(of: ":"), let ns = Int(raw[..<colon]),
              let target = map[ns], target != ns else { return raw }
        return "\(target):\(raw[raw.index(after: colon)...])"
    }

    func apply(to aliases: [EditableAlias]) {
        for alias in aliases {
            alias.nodeId = nodeId(alias.nodeId)
        }
    }

    func apply(to node: EditableNode, inlinedAliases: [String: String], aliases: [EditableAlias]) {
        func mapped(_ value: String) -> String { nodeId(inlinedAliases[value] ?? value) }

        // Only raw XML that still matches the model is carried over; an edited
        // value / definition must win over the imported XML afterwards too.
        let snapshot = node.snapshot()
        let pristineValue = snapshot.passthroughValueXml != nil
        let pristineDefinition = snapshot.passthroughDefinitionXml != nil

        node.nodeId = nodeId(node.nodeId)
        node.parentNodeId = nodeId(node.parentNodeId)
        node.browseName = qualifiedName(node.browseName)
        node.dataType = mapped(node.dataType)
        node.methodDeclarationId = nodeId(node.methodDeclarationId)
        for ref in node.references {
            ref.referenceType = mapped(ref.referenceType)
            ref.targetNodeId = mapped(ref.targetNodeId)
        }
        for argument in node.inputArguments + node.outputArguments {
            argument.dataType = mapped(argument.dataType)
        }
        node.structureFields = node.structureFields.map { field in
            var copy = field
            copy.dataType = mapped(field.dataType)
            return copy
        }

        // Imported XML may embed namespace indices that cannot be rewritten
        // reliably; drop it when indices change (the modeled data remains).
        if !isIdentity {
            if mentionsChangedNamespace(node.rawValueXml) { node.rawValueXml = nil; node.rawValueBasis = nil }
            if mentionsChangedNamespace(node.rawDefinitionXml) {
                node.rawDefinitionXml = nil; node.rawDefinitionBasis = nil
            }
            node.rawElements.removeAll { mentionsChangedNamespace($0.xml) }
        }

        defer { syncRawBasis(node, pristineValue: pristineValue, pristineDefinition: pristineDefinition) }
        guard !node.value.isEmpty, let transform = valueTransform(for: node, aliases: aliases) else { return }
        if NodeSetValueFormat.isArray(valueRank: node.valueRank, flag: node.valueIsArray) {
            let items = NodeSetValueFormat.splitList(node.value, allowSemicolon: false)
            node.value = NodeSetValueFormat.joinList(items.map(transform))
        } else {
            node.value = transform(node.value)
        }
    }

    /// Keep an untouched raw value / definition valid after its basis fields
    /// (data type, field types) were rewritten consistently. Raw XML of an
    /// edited value / definition is stale: it is dropped, so a later remap
    /// cannot make it match again and override the edit.
    private func syncRawBasis(_ node: EditableNode, pristineValue: Bool, pristineDefinition: Bool) {
        if node.rawValueXml != nil && !pristineValue {
            node.rawValueXml = nil
            node.rawValueBasis = nil
        }
        if node.rawDefinitionXml != nil && !pristineDefinition {
            node.rawDefinitionXml = nil
            node.rawDefinitionBasis = nil
        }
        if node.rawValueXml != nil {
            node.rawValueBasis = NodeSetRawValueBasis(value: node.value, dataType: node.dataType,
                                                      valueRank: node.valueRank, valueIsArray: node.valueIsArray)
        }
        if node.rawDefinitionXml != nil {
            node.rawDefinitionBasis = NodeSetRawDefinitionBasis(
                structureFields: node.structureFields, enumValues: node.enumValues,
                isUnion: node.isUnion, isOptionSet: node.isOptionSet)
        }
    }

    private func valueTransform(for node: EditableNode, aliases: [EditableAlias]) -> ((String) -> String)? {
        switch Self.valueKind(of: node, aliases: aliases) {
        case 17, 18: return nodeId
        case 20: return qualifiedName
        default: return nil
        }
    }

    /// ns=0 id of the value's data type when it is NodeId (17),
    /// ExpandedNodeId (18) or QualifiedName (20).
    private static func valueKind(of node: EditableNode, aliases: [EditableAlias]) -> UInt32? {
        let map = NodeSetStandardIds.aliasMap(aliases.map { ($0.name, $0.nodeId) })
        let resolved = NodeSetStandardIds.resolve(node.dataType, aliases: map)
        return NodeSetStandardIds.ns0NumericId(resolved)
    }

    /// True when a NodeId / QualifiedName value of `node` uses namespace `index`.
    static func valueUsesNamespace(_ node: EditableNode, index: Int, aliases: [EditableAlias]) -> Bool {
        let kind = valueKind(of: node, aliases: aliases)
        guard kind == 17 || kind == 18 || kind == 20 else { return false }
        let items = NodeSetValueFormat.isArray(valueRank: node.valueRank, flag: node.valueIsArray)
            ? NodeSetValueFormat.splitList(node.value, allowSemicolon: false) : [node.value]
        return items.contains { item in
            if kind == 20 {
                return item.contains(":") && Int(NodeSetXML.splitBrowseName(item).namespaceIndex) == index
            }
            return NodeSetStandardIds.namespaceIndex(ofNodeId: item) == index
        }
    }

    private func mentionsChangedNamespace(_ xml: String?) -> Bool {
        guard let xml else { return false }
        return map.contains { old, new in
            old != new && (xml.contains("ns=\(old);") || xml.contains("NamespaceIndex>\(old)<")
                || xml.contains("\"\(old):"))
        }
    }
}
