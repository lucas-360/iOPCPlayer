//
//  NodeSetValidator.swift
//  OPC_player
//
//  Pre-export checks of a NodeSet: problems that make a file fail to load in
//  open62541, UaModeler or SiOME are errors, questionable modeling is a
//  warning. Used by the exporter (results travel with the export) and by
//  the editors' Validate command, so both report the same findings.
//  Author: Lucas Abdulwahed
//

import Foundation

nonisolated enum NodeSetValidator {

    typealias Issue = NodeSetExportResult.ExportWarning

    static func validate(_ set: NodeSetSnapshot) -> [Issue] {
        var issues: [Issue] = []
        let aliases = set.aliasMap
        let table = set.namespaceTable
        let tableCount = (table.map(\.index).max() ?? 0) + 1
        let typeNames = NodeSetTypeNames(nodes: set.nodes, aliases: aliases)

        checkNamespaceTable(set, table: table, issues: &issues)

        // Duplicate NodeIds (the exporter would write both nodes).
        var nodesById: [String: NodeSnapshot] = [:]
        var reportedDuplicates = Set<String>()
        for node in set.nodes {
            if nodesById[node.nodeId] == nil {
                nodesById[node.nodeId] = node
            } else if reportedDuplicates.insert(node.nodeId).inserted {
                issues.append(Issue(nodeId: node.nodeId, field: "NodeId",
                                    message: String(localized: "Duplicate NodeId: \(node.nodeId)"),
                                    severity: .error))
            }
        }

        // Namespaces that contain nodes of this set: references into them must resolve.
        var localNamespaces: Set<Int> = [set.modelNamespaceIndex]
        for node in set.nodes {
            if let ns = NodeSetStandardIds.namespaceIndex(ofNodeId: node.nodeId) { localNamespaces.insert(ns) }
        }
        var usedNamespaces = Set<Int>()

        func checkNamespace(_ nodeId: String, of node: NodeSnapshot, field: String) {
            guard let ns = NodeSetStandardIds.namespaceIndex(ofNodeId: nodeId) else { return }
            usedNamespaces.insert(ns)
            if ns >= tableCount {
                issues.append(Issue(nodeId: node.nodeId, field: field,
                                    message: String(localized: "\(nodeId) uses namespace index \(ns), which is not in the namespace table."),
                                    severity: .error))
            }
        }

        func checkTypeName(_ value: String, kind: NodeSetTypeNames.Kind, of node: NodeSnapshot, field: String) {
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return }
            switch typeNames.resolution(of: trimmed, kind: kind) {
            case .unresolved:
                issues.append(Issue(nodeId: node.nodeId, field: field,
                                    message: String(localized: "\(trimmed) is neither an alias, a NodeId nor a known type name."),
                                    severity: .error))
            case .asIs:
                let resolved = aliases[trimmed] ?? trimmed
                if NodeSetStandardIds.isNodeId(resolved) { checkNamespace(resolved, of: node, field: field) }
            case .standard, .local:
                break
            }
        }

        /// parent NodeId → BrowseName → NodeIds of the children with that name.
        var childNames: [String: [String: Set<String>]] = [:]
        func addChild(_ child: NodeSnapshot, of parent: String) {
            guard !parent.isEmpty, !child.nodeId.isEmpty else { return }
            childNames[parent, default: [:]][child.browseName, default: []].insert(child.nodeId)
        }
        func placesChild(_ referenceType: String) -> Bool {
            NodeSetStandardIds.referenceNumericId(referenceType, aliases: aliases)
                .map { NodeSetStandardIds.placementReferenceIds.contains($0) } ?? false
        }
        for node in set.nodes {
            if node.nodeId.isEmpty {
                issues.append(Issue(nodeId: nil, field: "NodeId",
                                    message: String(localized: "Node '\(node.displayName)' has an empty NodeId"),
                                    severity: .error))
            } else if !NodeSetStandardIds.isNodeId(node.nodeId) {
                issues.append(Issue(nodeId: node.nodeId, field: "NodeId",
                                    message: String(localized: "\(node.nodeId) is not a valid NodeId (expected ns=N;i=…, s=…, g=… or b=…)."),
                                    severity: .error))
            } else {
                checkNamespace(node.nodeId, of: node, field: "NodeId")
            }

            let (browseNs, browseLocal) = NodeSetXML.splitBrowseName(node.browseName)
            if browseLocal.isEmpty {
                issues.append(Issue(nodeId: node.nodeId, field: "BrowseName",
                                    message: String(localized: "Node '\(node.nodeId)' has an empty BrowseName"),
                                    severity: .error))
            } else if Int(browseNs) >= tableCount {
                issues.append(Issue(nodeId: node.nodeId, field: "BrowseName",
                                    message: String(localized: "The BrowseName \(node.browseName) uses namespace index \(browseNs), which is not in the namespace table."),
                                    severity: .error))
            } else if !node.browseName.contains(":"),
                      (NodeSetStandardIds.namespaceIndex(ofNodeId: node.nodeId) ?? 0) > 0,
                      !NodeSetXML.standardChildBrowseNames.contains(browseLocal) {
                // NodeSet semantics: no prefix = namespace 0.
                issues.append(Issue(nodeId: node.nodeId, field: "BrowseName",
                                    message: String(localized: "The BrowseName \(node.browseName) has no namespace prefix and is therefore in namespace 0. Add a prefix such as \(set.modelNamespaceIndex):\(browseLocal) unless it is a standard name."),
                                    severity: .warning))
            }

            if !node.parentNodeId.isEmpty {
                checkNamespace(node.parentNodeId, of: node, field: "ParentNodeId")
                if nodesById[node.parentNodeId] == nil,
                   let ns = NodeSetStandardIds.namespaceIndex(ofNodeId: node.parentNodeId), localNamespaces.contains(ns) {
                    issues.append(Issue(nodeId: node.nodeId, field: "ParentNodeId",
                                        message: String(localized: "The parent \(node.parentNodeId) does not exist in this NodeSet."),
                                        severity: .error))
                }
                addChild(node, of: node.parentNodeId)
            }

            if node.nodeClass == .variable {
                if node.userAccessLevel & ~node.accessLevel != 0 {
                    issues.append(Issue(nodeId: node.nodeId, field: "UserAccessLevel",
                                        message: String(localized: "UserAccessLevel of '\(node.displayName)' grants rights that AccessLevel does not (it must be a subset)."),
                                        severity: .warning))
                } else if node.accessLevel & 0x02 != 0 && node.userAccessLevel & 0x02 == 0 {
                    issues.append(Issue(nodeId: node.nodeId, field: "UserAccessLevel",
                                        message: String(localized: "'\(node.displayName)' is writable, but UserAccessLevel does not allow writing: clients will get BadUserAccessDenied."),
                                        severity: .info))
                }
            }

            if node.nodeClass == .variable || node.nodeClass == .variableType {
                if node.dataType.isEmpty && node.nodeClass == .variable {
                    issues.append(Issue(nodeId: node.nodeId, field: "DataType",
                                        message: String(localized: "Variable '\(node.displayName)' has no DataType"),
                                        severity: .warning))
                }
                checkTypeName(node.dataType, kind: .dataType, of: node, field: "DataType")
            }
            for argument in node.inputArguments + node.outputArguments {
                checkTypeName(argument.dataType, kind: .dataType, of: node, field: "Arguments")
            }
            for field in node.structureFields {
                checkTypeName(field.dataType, kind: .dataType, of: node, field: "Definition")
            }

            var hasTypeDefinition = false
            for ref in node.references {
                if ref.targetNodeId.trimmingCharacters(in: .whitespaces).isEmpty {
                    issues.append(Issue(nodeId: node.nodeId, field: "References",
                                        message: String(localized: "A \(ref.referenceType) reference of '\(node.displayName)' has no target."),
                                        severity: .error))
                    continue
                }
                checkTypeName(ref.referenceType, kind: .referenceType, of: node, field: "References")
                if placesChild(ref.referenceType) {
                    if !ref.isForward {
                        addChild(node, of: aliases[ref.targetNodeId] ?? ref.targetNodeId)
                    } else if let child = nodesById[aliases[ref.targetNodeId] ?? ref.targetNodeId] {
                        addChild(child, of: node.nodeId)
                    }
                }
                if ref.isForward && NodeSetStandardIds.isReferenceType(ref.referenceType, 40, aliases: aliases) {
                    hasTypeDefinition = true
                }
                let target = aliases[ref.targetNodeId] ?? ref.targetNodeId
                checkNamespace(target, of: node, field: "References")
                if nodesById[target] == nil,
                   let ns = NodeSetStandardIds.namespaceIndex(ofNodeId: target), ns > 0, localNamespaces.contains(ns) {
                    issues.append(Issue(nodeId: node.nodeId, field: "References",
                                        message: String(localized: "Reference target \(ref.targetNodeId) does not exist in this NodeSet."),
                                        severity: .error))
                }
            }
            if (node.nodeClass == .object || node.nodeClass == .variable) && !hasTypeDefinition {
                issues.append(Issue(nodeId: node.nodeId, field: "References",
                                    message: String(localized: "Node '\(node.displayName)' missing HasTypeDefinition reference"),
                                    severity: .warning))
            }

            checkEnumeration(node, issues: &issues)
        }

        // Servers refuse such a model (Bad_BrowseNameDuplicated, UA Part 4).
        for (parent, names) in childNames.sorted(by: { $0.key < $1.key }) {
            for (name, children) in names.sorted(by: { $0.key < $1.key }) where children.count > 1 {
                issues.append(Issue(nodeId: parent, field: "BrowseName",
                                    message: String(localized: "\(children.count) children of \(parent) share the BrowseName \(name)."),
                                    severity: .error))
            }
        }

        // Types with the same BrowseName collide in generated code (nodeset
        // compiler) and confuse clients that resolve types by name.
        var typesByName: [String: [String]] = [:]
        for node in set.nodes where [.objectType, .variableType, .dataType, .referenceType].contains(node.nodeClass) {
            typesByName[node.browseName, default: []].append(node.nodeId)
        }
        for (name, ids) in typesByName.sorted(by: { $0.key < $1.key }) where ids.count > 1 {
            issues.append(Issue(nodeId: ids[1], field: "BrowseName",
                                message: String(localized: "\(ids.count) types share the BrowseName \(name): \(ids.joined(separator: ", "))."),
                                severity: .warning))
        }

        // Namespaces used without nodes here need their model as RequiredModel.
        let required = Set(set.requiredModels.map(\.modelUri))
        for ns in usedNamespaces.subtracting(localNamespaces).sorted() where ns > 0 {
            guard let uri = table.first(where: { $0.index == ns })?.uri, !required.contains(uri) else { continue }
            issues.append(Issue(nodeId: nil, field: "RequiredModels",
                                message: String(localized: "Namespace \(uri) is used but not listed as a required model; load that NodeSet as well."),
                                severity: .warning))
        }
        return issues
    }

    private static func checkNamespaceTable(_ set: NodeSetSnapshot, table: [NamespaceSnapshot], issues: inout [Issue]) {
        if table.isEmpty {
            issues.append(Issue(nodeId: nil, field: "NamespaceUris",
                                message: String(localized: "No namespace URIs defined"), severity: .error))
            return
        }
        let modelUri = set.namespaceUri
        if modelUri.isEmpty || !table.contains(where: { $0.index > 0 && $0.uri == modelUri }) {
            issues.append(Issue(nodeId: nil, field: "NamespaceUris",
                                message: String(localized: "The model URI is not in the namespace table, so ns=\(set.modelNamespaceIndex) and the model would refer to different namespaces."),
                                severity: .error))
        }
        var seen = Set<String>()
        for ns in table {
            if ns.uri.trimmingCharacters(in: .whitespaces).isEmpty {
                issues.append(Issue(nodeId: nil, field: "NamespaceUris",
                                    message: String(localized: "Namespace ns=\(ns.index) has an empty URI."), severity: .error))
            } else if !seen.insert(ns.uri).inserted {
                issues.append(Issue(nodeId: nil, field: "NamespaceUris",
                                    message: String(localized: "The namespace URI \(ns.uri) is listed more than once."), severity: .error))
            }
        }
    }

    private static func checkEnumeration(_ node: NodeSnapshot, issues: inout [Issue]) {
        guard node.nodeClass == .dataType, !node.enumValues.isEmpty else { return }
        var seen = Set<Int64>()
        for entry in node.enumValues where !seen.insert(entry.value).inserted {
            issues.append(Issue(nodeId: node.nodeId, field: "Definition",
                                message: node.isOptionSet
                                    ? String(localized: "Bit \(entry.value) is used more than once.")
                                    : String(localized: "The value \(entry.value) is used more than once."),
                                severity: .error))
        }
        if node.isOptionSet {
            for entry in node.enumValues where entry.value < 0 || entry.value > 63 {
                issues.append(Issue(nodeId: node.nodeId, field: "Definition",
                                    message: String(localized: "Bit \(entry.value) of \(entry.name) is outside 0…63."),
                                    severity: .error))
            }
        } else {
            for entry in node.enumValues where entry.value < Int64(Int32.min) || entry.value > Int64(Int32.max) {
                issues.append(Issue(nodeId: node.nodeId, field: "Definition",
                                    message: String(localized: "The value of \(entry.name) does not fit into Int32."),
                                    severity: .error))
            }
        }
    }
}
