//
//  NodeSetExporter.swift
//  OPC_player
//
//  Comprehensive NodeSet2.xml exporter for OPC UA NodeSet files
//  Fully compatible with OPC Foundation specifications and tools like SiOME, UAModeler
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

// Export Configuration

/// Configuration options for NodeSet export
nonisolated struct NodeSetExportConfiguration: Sendable, Hashable {
    /// Include XML declaration and encoding
    var includeXmlDeclaration: Bool = true

    /// Include schema locations for validation
    var includeSchemaLocation: Bool = true

    /// Include LastModified attribute on nodes
    var includeLastModified: Bool = false

    /// Include WriteMask and UserWriteMask attributes (only written when non-zero)
    var includeWriteMasks: Bool = true

    /// Include documentation/description elements
    var includeDocumentation: Bool = true

    /// Include value elements for variables
    var includeValues: Bool = true

    /// Include extension objects
    var includeExtensions: Bool = true

    /// Pretty print with indentation
    var prettyPrint: Bool = true

    /// Indentation string (spaces or tabs)
    var indentation: String = "  "

    static let `default` = NodeSetExportConfiguration()
    static let minimal = NodeSetExportConfiguration(
        includeLastModified: false,
        includeWriteMasks: false,
        includeDocumentation: false,
        includeValues: false,
        includeExtensions: false
    )
}

// Export Result

nonisolated struct NodeSetExportResult: Sendable {
    let xml: String
    let statistics: ExportStatistics
    /// Validation findings plus problems met while writing (e.g. values that
    /// have no XML representation). Errors mean the file will likely not load.
    let warnings: [ExportWarning]
    let generatedAt: Date

    var hasErrors: Bool { warnings.contains { $0.severity == .error } }

    struct ExportStatistics: Sendable {
        let totalNodes: Int
        let nodesByClass: [String: Int]
        let totalReferences: Int
        let namespacesCount: Int
        let aliasesCount: Int
        let fileSize: Int
    }

    struct ExportWarning: Sendable, Hashable, Identifiable {
        let id: UUID
        let nodeId: String?
        /// Affected attribute or section ("NodeId", "References", …), "" if none.
        let field: String
        let message: String
        let severity: Severity

        init(nodeId: String?, field: String = "", message: String, severity: Severity) {
            self.id = UUID()
            self.nodeId = nodeId
            self.field = field
            self.message = message
            self.severity = severity
        }

        enum Severity: String, Sendable {
            case info, warning, error
        }
    }
}

// Built-in Value Type Resolution

/// Resolves a (possibly custom) DataType to the built-in type whose XML/C
/// representation carries its values. Shared by exporter and code generator.
nonisolated enum NodeSetBuiltinTypeResolver {

    /// Built-in types whose values map onto the editor's string representation.
    static let supportedBuiltins: Set<String> = [
        "Boolean", "SByte", "Byte", "Int16", "UInt16", "Int32", "UInt32", "Int64", "UInt64",
        "Float", "Double", "String", "DateTime", "Guid", "ByteString", "NodeId",
        "ExpandedNodeId", "StatusCode", "QualifiedName", "LocalizedText"
    ]

    /// Pseudo type name for the Range structure (EURange etc.).
    static let range = "Range"

    private static let ns0Types: [UInt32: String] = [
        1: "Boolean", 2: "SByte", 3: "Byte", 4: "Int16", 5: "UInt16", 6: "Int32",
        7: "UInt32", 8: "Int64", 9: "UInt64", 10: "Float", 11: "Double", 12: "String",
        13: "DateTime", 14: "Guid", 15: "ByteString", 17: "NodeId", 18: "ExpandedNodeId",
        19: "StatusCode", 20: "QualifiedName", 21: "LocalizedText",
        // Well-known ns=0 subtypes of built-in types.
        29: "Int32", 30: "ByteString", 288: "UInt32", 289: "UInt32", 290: "Double",
        291: "String", 294: "DateTime", 295: "String", 311: "ByteString", 388: "NodeId",
        521: "ByteString", 884: range, 2000: "ByteString", 2001: "ByteString",
        2002: "ByteString", 2003: "ByteString", 12877: "String", 12878: "String",
        12879: "String", 12880: "String", 12881: "String", 15031: "Byte", 15033: "Byte",
        15406: "UInt32", 16307: "ByteString", 20998: "UInt32", 23751: "String", 24263: "String",
        347: "UInt32", 94: "UInt32", 95: "UInt16", 17588: "UInt32"
    ]

    /// Built-in element name (or `range`) for `dataType`, following HasSubtype
    /// chains of custom DataTypes. nil = no representable built-in type.
    static func builtinTypeName(for dataType: String,
                                aliases: [String: String],
                                nodesById: [String: NodeSnapshot]) -> String? {
        var current = dataType.trimmingCharacters(in: .whitespaces)
        var visited = Set<String>()
        for _ in 0..<32 {
            guard !current.isEmpty, visited.insert(current).inserted else { return nil }
            let resolved = NodeSetStandardIds.resolve(current, aliases: aliases)
            if let numeric = NodeSetStandardIds.ns0NumericId(resolved) {
                return ns0Types[numeric]
            }
            if supportedBuiltins.contains(resolved) { return resolved }
            guard let node = nodesById[resolved], node.nodeClass == .dataType else { return nil }
            // OptionSets carry their base UInteger type; follow the supertype.
            if !node.enumValues.isEmpty && !node.isOptionSet { return "Int32" }
            if !node.structureFields.isEmpty { return nil }
            guard let supertype = node.references.first(where: {
                !$0.isForward && NodeSetStandardIds.isReferenceType($0.referenceType, 45, aliases: aliases)
            }) else { return nil }
            current = supertype.targetNodeId
        }
        return nil
    }

    /// "i=N" / "ns=0;i=N" → N.
    static func ns0NumericId(_ nodeId: String) -> UInt32? {
        NodeSetStandardIds.ns0NumericId(nodeId)
    }

    /// True when the values are 0, 1, 2, … in order, i.e. representable as
    /// EnumStrings (index = value). Otherwise only EnumValues is correct.
    static func isContiguousFromZero(_ values: [EnumValueEntry]) -> Bool {
        values.enumerated().allSatisfy { Int64($0.offset) == $0.element.value }
    }
}

// Derived standard children

/// Standard property / encoding children that exporter and C++ generator
/// rebuild from the owner's model (method arguments, enum and OptionSet
/// values, the default binary encoding). Their BrowseNames live in ns=0.
nonisolated enum NodeSetDerivedKind: String, Sendable, CaseIterable {
    case inputArguments = "InputArguments"
    case outputArguments = "OutputArguments"
    case enumStrings = "EnumStrings"
    case enumValues = "EnumValues"
    case optionSetValues = "OptionSetValues"
    case defaultBinary = "Default Binary"

    var ownerClass: EditableNodeClass {
        switch self {
        case .inputArguments, .outputArguments: return .method
        case .enumStrings, .enumValues, .optionSetValues, .defaultBinary: return .dataType
        }
    }

    /// Kind of a node by its BrowseName (namespace 0 only).
    init?(browseName: String) {
        let (ns, name) = NodeSetXML.splitBrowseName(browseName)
        guard ns == 0 else { return nil }
        self.init(rawValue: name)
    }
}

/// Existing derived children of a node list (one per owner and kind).
nonisolated struct NodeSetDerivedChildren: Sendable {
    /// owner NodeId → kind → child NodeId.
    private(set) var childByOwner: [String: [NodeSetDerivedKind: String]] = [:]
    /// child node id (snapshot UUID) → (owner NodeId, kind).
    private(set) var ownerByChild: [UUID: (ownerId: String, kind: NodeSetDerivedKind)] = [:]

    init(nodes: [NodeSnapshot], nodesById: [String: NodeSnapshot]) {
        func register(_ child: NodeSnapshot, ownerId: String) -> Bool {
            guard let kind = NodeSetDerivedKind(browseName: child.browseName),
                  let owner = nodesById[ownerId], owner.id != child.id,
                  owner.nodeClass == kind.ownerClass,
                  childByOwner[ownerId]?[kind] == nil,
                  ownerByChild[child.id] == nil else { return false }
            childByOwner[ownerId, default: [:]][kind] = child.nodeId
            ownerByChild[child.id] = (ownerId, kind)
            return true
        }
        for node in nodes where NodeSetDerivedKind(browseName: node.browseName) != nil {
            var candidates: [String] = []
            if !node.parentNodeId.isEmpty { candidates.append(node.parentNodeId) }
            candidates += node.references.filter { !$0.isForward }.map(\.targetNodeId)
            for ownerId in candidates where register(node, ownerId: ownerId) { break }
        }
        for owner in nodes where owner.nodeClass == .method || owner.nodeClass == .dataType {
            for ref in owner.references where ref.isForward {
                if let child = nodesById[ref.targetNodeId] {
                    _ = register(child, ownerId: owner.nodeId)
                }
            }
        }
    }

    func child(_ kind: NodeSetDerivedKind, of ownerId: String) -> String? {
        childByOwner[ownerId]?[kind]
    }
}

// Type name resolution

/// Resolves DataType / ReferenceType text the way the exporter writes it:
/// alias, NodeId, ns=0 standard name, or the BrowseName of a type modeled in
/// the set. Shared by exporter and validator so both agree.
nonisolated struct NodeSetTypeNames: Sendable {
    enum Kind: Sendable { case dataType, referenceType }

    let aliases: [String: String]
    /// Local BrowseName → NodeId of DataTypes / ReferenceTypes in the set.
    private let localDataTypes: [String: String]
    private let localReferenceTypes: [String: String]

    init(nodes: [NodeSnapshot], aliases: [String: String]) {
        self.aliases = aliases
        var dataTypes: [String: String] = [:]
        var referenceTypes: [String: String] = [:]
        for node in nodes {
            let local = NodeSetXML.localBrowseName(node.browseName)
            switch node.nodeClass {
            case .dataType: if dataTypes[local] == nil { dataTypes[local] = node.nodeId }
            case .referenceType: if referenceTypes[local] == nil { referenceTypes[local] = node.nodeId }
            default: break
            }
        }
        localDataTypes = dataTypes
        localReferenceTypes = referenceTypes
    }

    enum Resolution: Equatable, Sendable {
        /// Written as is (alias name or NodeId).
        case asIs
        /// ns=0 standard name; an alias to this NodeId must exist.
        case standard(String)
        /// Name of a type in this set; written as its NodeId.
        case local(String)
        case unresolved
    }

    func resolution(of value: String, kind: Kind) -> Resolution {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if aliases[trimmed] != nil || NodeSetStandardIds.isNodeId(trimmed) { return .asIs }
        let standard = kind == .dataType
            ? NodeSetStandardIds.dataTypes[trimmed] ?? NodeSetStandardIds.referenceTypes[trimmed]
            : NodeSetStandardIds.referenceTypes[trimmed] ?? NodeSetStandardIds.dataTypes[trimmed]
        if let standard { return .standard("i=\(standard)") }
        let local = kind == .dataType ? localDataTypes[trimmed] : localReferenceTypes[trimmed]
        if let local { return .local(local) }
        return .unresolved
    }
}

// NodeSet Exporter

/// Writes NodeSet2.xml from a `NodeSetSnapshot`. Not thread-safe: use one
/// instance per export. `exportInBackground` runs off the main actor.
nonisolated final class NodeSetExporter {

    private let configuration: NodeSetExportConfiguration
    private var warnings: [NodeSetExportResult.ExportWarning] = []
    private var indent: Int = 0

    // Per-export lookup state.
    private var nodesById: [String: NodeSnapshot] = [:]
    private var aliasIdByName: [String: String] = [:]
    private var aliasNameById: [String: String] = [:]
    private var typeNames = NodeSetTypeNames(nodes: [], aliases: [:])
    private var derived = NodeSetDerivedChildren(nodes: [], nodesById: [:])
    /// Aliases added for standard names that the set uses without an alias.
    private var addedAliases: [String: String] = [:]
    /// Imported EnumStrings children that no longer fit (non-contiguous values).
    private var suppressedChildren: Set<String> = []
    private var placer = NodeSetPlacement(nodes: [], nodesById: [:], aliases: [:])

    init(configuration: NodeSetExportConfiguration) {
        self.configuration = configuration
    }

    convenience init() {
        self.init(configuration: NodeSetExportConfiguration())
    }

    // Public Export Methods

    /// Export the current state of an EditableNodeSet (synchronous, on the
    /// main actor). Prefer `exportInBackground` for large sets.
    @MainActor
    func export(_ nodeSet: EditableNodeSet) -> NodeSetExportResult {
        export(nodeSet.snapshot())
    }

    /// Export a snapshot on the concurrent executor. Cancelling the calling
    /// task stops the export with `CancellationError`.
    @concurrent
    static func exportInBackground(_ snapshot: NodeSetSnapshot,
                                   configuration: NodeSetExportConfiguration = .default) async throws -> NodeSetExportResult {
        try NodeSetExporter(configuration: configuration).export(snapshot) {
            try Task.checkCancellation()
        }
    }

    /// Export a snapshot synchronously on the current executor.
    func export(_ snapshot: NodeSetSnapshot) -> NodeSetExportResult {
        export(snapshot) {}
    }

    /// `checkpoint` runs every few hundred nodes (cancellation point).
    private func export(_ snapshot: NodeSetSnapshot,
                        checkpoint: () throws -> Void) rethrows -> NodeSetExportResult {
        warnings = NodeSetValidator.validate(snapshot)
        indent = 0
        prepareLookups(snapshot)

        // Nodes first: they determine which aliases are needed.
        let nodesXml = try buildNodes(snapshot, checkpoint: checkpoint)

        var xml = ""
        if configuration.includeXmlDeclaration {
            xml += "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
        }
        xml += buildRootElement(snapshot)
        xml += buildNamespaceUris(snapshot)
        xml += buildModels(snapshot)
        let aliases = effectiveAliases(snapshot)
        xml += buildAliases(aliases)
        if configuration.includeExtensions, let extensions = snapshot.extensionsXml {
            xml += line(extensions)
        }
        xml += nodesXml
        xml += "</UANodeSet>\n"

        let stats = calculateStatistics(snapshot, xml: xml, aliasCount: aliases.count)
        return NodeSetExportResult(xml: xml, statistics: stats, warnings: warnings, generatedAt: Date())
    }

    /// Export to Data for file writing
    @MainActor
    func exportToData(_ nodeSet: EditableNodeSet) -> Data? {
        export(nodeSet).xml.data(using: .utf8)
    }

    /// Export directly to file URL
    @MainActor
    func exportToFile(_ nodeSet: EditableNodeSet, url: URL) throws {
        try export(nodeSet).xml.write(to: url, atomically: true, encoding: .utf8)
    }

    // Lookups

    /// Index nodes and detect existing InputArguments/EnumStrings/... children,
    /// so they are emitted once (no BadBrowseNameDuplicated on load).
    private func prepareLookups(_ snapshot: NodeSetSnapshot) {
        nodesById = Dictionary(snapshot.nodes.map { ($0.nodeId, $0) }, uniquingKeysWith: { first, _ in first })
        aliasIdByName = snapshot.aliasMap
        aliasNameById = Dictionary(snapshot.aliases.map { ($0.nodeId, $0.name) }, uniquingKeysWith: { first, _ in first })
        typeNames = NodeSetTypeNames(nodes: snapshot.nodes, aliases: aliasIdByName)
        derived = NodeSetDerivedChildren(nodes: snapshot.nodes, nodesById: nodesById)
        placer = NodeSetPlacement(nodes: snapshot.nodes, nodesById: nodesById, aliases: aliasIdByName)
        addedAliases = [:]
        suppressedChildren = []

        // EnumStrings is positional (index = value): an imported EnumStrings
        // child of an enum whose values are no longer 0…n-1 is replaced by EnumValues.
        for node in snapshot.nodes where node.nodeClass == .dataType && !node.isOptionSet && !node.enumValues.isEmpty {
            guard let child = derived.child(.enumStrings, of: node.nodeId),
                  !NodeSetBuiltinTypeResolver.isContiguousFromZero(node.enumValues) else { continue }
            suppressedChildren.insert(child)
            warnings.append(.init(
                nodeId: node.nodeId, field: "EnumStrings",
                message: String(localized: "The values of enumeration \(node.nodeId) are not 0, 1, 2, …; its EnumStrings property is replaced by EnumValues."),
                severity: .info))
        }
    }

    /// Attribute text for a DataType / ReferenceType: aliases and NodeIds as
    /// is (NodeIds shortened to an existing alias), standard names get an
    /// alias added, names of local types become their NodeId.
    private func typeAttr(_ value: String, _ kind: NodeSetTypeNames.Kind) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        switch typeNames.resolution(of: trimmed, kind: kind) {
        case .asIs:
            if aliasIdByName[trimmed] != nil { return trimmed }
            return aliasNameById[trimmed] ?? trimmed
        case .standard(let nodeId):
            if let existing = aliasNameById[nodeId] { return existing }
            addedAliases[trimmed] = nodeId
            return trimmed
        case .local(let nodeId):
            return aliasNameById[nodeId] ?? nodeId
        case .unresolved:
            // Reported by NodeSetValidator; written unchanged.
            return trimmed
        }
    }

    private func referenceTypeAttr(_ value: String) -> String { typeAttr(value, .referenceType) }

    /// DataType as a NodeId (structure fields, arguments: no aliases allowed).
    private func dataTypeNodeId(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        switch typeNames.resolution(of: trimmed, kind: .dataType) {
        case .asIs: return aliasIdByName[trimmed] ?? trimmed
        case .standard(let nodeId), .local(let nodeId): return nodeId
        case .unresolved: return trimmed
        }
    }

    private func isReference(_ referenceType: String, _ id: UInt32) -> Bool {
        NodeSetStandardIds.isReferenceType(referenceType, id, aliases: aliasIdByName)
    }

    // Root Element

    private func buildRootElement(_ snapshot: NodeSetSnapshot) -> String {
        var attrs: [(String, String)] = []

        // Required namespaces
        attrs.append(("xmlns", "http://opcfoundation.org/UA/2011/03/UANodeSet.xsd"))
        attrs.append(("xmlns:xsi", "http://www.w3.org/2001/XMLSchema-instance"))
        attrs.append(("xmlns:xsd", "http://www.w3.org/2001/XMLSchema"))
        attrs.append(("xmlns:uax", "http://opcfoundation.org/UA/2008/02/Types.xsd"))

        // Optional schema location
        if configuration.includeSchemaLocation {
            let schemaLocation = "http://opcfoundation.org/UA/2011/03/UANodeSet.xsd " +
                "https://opcfoundation.org/UA/schemas/1.05/UANodeSet.xsd"
            attrs.append(("xsi:schemaLocation", schemaLocation))
        }

        // LastModified
        if configuration.includeLastModified {
            attrs.append(("LastModified", formatDateTime(snapshot.modifiedAt)))
        }

        var xml = "<UANodeSet"
        for (name, value) in attrs {
            if configuration.prettyPrint {
                xml += "\n    \(name)=\"\(escapeAttr(value))\""
            } else {
                xml += " \(name)=\"\(escapeAttr(value))\""
            }
        }
        xml += ">\n"

        return xml
    }

    // Namespace URIs

    private func buildNamespaceUris(_ snapshot: NodeSetSnapshot) -> String {
        var xml = ""
        xml += line("<NamespaceUris>")
        indent += 1

        // Skip ns=0 (OPC UA namespace) - it's implicit
        for ns in snapshot.namespaceTable where ns.index > 0 {
            xml += line("<Uri>\(escapeXml(ns.uri))</Uri>")
        }

        indent -= 1
        xml += line("</NamespaceUris>")
        xml += "\n"
        return xml
    }

    // Models

    private func buildModels(_ snapshot: NodeSetSnapshot) -> String {
        var xml = ""
        xml += line("<Models>")
        indent += 1

        // Main model: its URI is the model namespace entry of the table.
        var modelAttrs = "ModelUri=\"\(escapeAttr(snapshot.namespaceUri))\""
        modelAttrs += " Version=\"\(escapeAttr(snapshot.version))\""
        modelAttrs += " PublicationDate=\"\(formatDateTime(snapshot.publicationDate))\""
        modelAttrs += extraAttributeText(snapshot.modelExtraAttributes)
        xml += buildModel(attributes: modelAttrs, requiredModels: snapshot.requiredModels.map {
            NodeSetRequiredModelInfo(modelUri: $0.modelUri, version: $0.version, publicationDate: $0.publicationDate,
                                     extraAttributes: $0.extraAttributes)
        })

        for model in snapshot.additionalModels {
            var attrs = "ModelUri=\"\(escapeAttr(model.modelUri))\""
            if let version = model.version { attrs += " Version=\"\(escapeAttr(version))\"" }
            if let date = model.publicationDate { attrs += " PublicationDate=\"\(escapeAttr(date))\"" }
            attrs += extraAttributeText(model.extraAttributes)
            xml += buildModel(attributes: attrs, requiredModels: model.requiredModels)
        }

        indent -= 1
        xml += line("</Models>")
        xml += "\n"
        return xml
    }

    private func buildModel(attributes: String, requiredModels: [NodeSetRequiredModelInfo]) -> String {
        guard !requiredModels.isEmpty else { return line("<Model \(attributes) />") }
        var xml = line("<Model \(attributes)>")
        indent += 1
        for req in requiredModels {
            var reqAttrs = "ModelUri=\"\(escapeAttr(req.modelUri))\""
            if let version = req.version {
                reqAttrs += " Version=\"\(escapeAttr(version))\""
            }
            if let pubDate = req.publicationDate {
                reqAttrs += " PublicationDate=\"\(escapeAttr(pubDate))\""
            }
            reqAttrs += extraAttributeText(req.extraAttributes)
            xml += line("<RequiredModel \(reqAttrs) />")
        }
        indent -= 1
        xml += line("</Model>")
        return xml
    }

    /// ` Name="value"` for each attribute kept from the import.
    private func extraAttributeText(_ attributes: [NodeSetXMLAttribute]) -> String {
        attributes.map { " \($0.name)=\"\(escapeAttr($0.value))\"" }.joined()
    }

    // Aliases

    private func effectiveAliases(_ snapshot: NodeSetSnapshot) -> [(name: String, nodeId: String)] {
        var seen = Set<String>()
        var result: [(name: String, nodeId: String)] = []
        for alias in snapshot.aliases where seen.insert(alias.name).inserted {
            result.append((alias.name, alias.nodeId))
        }
        for (name, nodeId) in addedAliases where seen.insert(name).inserted {
            result.append((name, nodeId))
        }
        return result.sorted { $0.name < $1.name }
    }

    private func buildAliases(_ aliases: [(name: String, nodeId: String)]) -> String {
        guard !aliases.isEmpty else { return "" }

        var xml = ""
        xml += line("<Aliases>")
        indent += 1
        for alias in aliases {
            xml += line("<Alias Alias=\"\(escapeAttr(alias.name))\">\(escapeXml(alias.nodeId))</Alias>")
        }
        indent -= 1
        xml += line("</Aliases>")
        xml += "\n"
        return xml
    }

    // Nodes

    private func buildNodes(_ snapshot: NodeSetSnapshot, checkpoint: () throws -> Void) rethrows -> String {
        var xml = ""

        // Group and sort nodes by class for better organization
        let nodesByClass = Dictionary(grouping: snapshot.nodes) { $0.nodeClass }
        let orderedClasses: [EditableNodeClass] = [
            .dataType, .referenceType, .objectType, .variableType,
            .object, .variable, .method, .view
        ]

        var written = 0
        for nodeClass in orderedClasses {
            guard let nodes = nodesByClass[nodeClass] else { continue }
            // Sort nodes within class by browse name
            for node in nodes.sorted(by: { $0.browseName < $1.browseName })
            where !suppressedChildren.contains(node.nodeId) {
                xml += buildNode(node)
                written += 1
                if written % 500 == 0 { try checkpoint() }
            }
        }

        return xml
    }

    /// Unmodeled child elements in UANodeSet.xsd order around the references.
    private static let rawElementsBeforeReferences: Set<String> = ["Category", "Documentation"]
    private static let rawElementsAfterReferences: Set<String> = ["RolePermissions", "Extensions"]

    private func buildNode(_ node: NodeSnapshot) -> String {
        var xml = ""
        let derivedInfo = derived.ownerByChild[node.id]
        let derivedOwner = derivedInfo.flatMap { nodesById[$0.ownerId] }

        var attrs: [(String, String)] = []
        attrs.append(("NodeId", node.nodeId))
        attrs.append(("BrowseName", node.browseName))

        // ParentNodeId exists on UAInstance only (UANodeSet.xsd), not on types.
        if !node.parentNodeId.isEmpty && [.object, .variable, .method, .view].contains(node.nodeClass) {
            attrs.append(("ParentNodeId", node.parentNodeId))
        }

        // Node class specific attributes
        switch node.nodeClass {
        case .variable, .variableType:
            if !node.dataType.isEmpty {
                attrs.append(("DataType", typeAttr(node.dataType, .dataType)))
            }
            attrs.append(("ValueRank", String(node.valueRank)))

            if let derivedInfo, let derivedOwner,
               derivedInfo.kind == .inputArguments || derivedInfo.kind == .outputArguments {
                // Keep ArrayDimensions consistent with the regenerated Value.
                let count = derivedInfo.kind == .inputArguments
                    ? derivedOwner.inputArguments.count : derivedOwner.outputArguments.count
                attrs.append(("ArrayDimensions", String(count)))
            } else if !node.arrayDimensions.isEmpty {
                attrs.append(("ArrayDimensions", node.arrayDimensions))
            }

            if node.nodeClass == .variable {
                attrs.append(("AccessLevel", String(node.accessLevel)))
                attrs.append(("UserAccessLevel", String(node.userAccessLevel)))
                if node.historizing {
                    attrs.append(("Historizing", "true"))
                }
                if node.minimumSamplingInterval != 0 {
                    attrs.append(("MinimumSamplingInterval", String(node.minimumSamplingInterval)))
                }
            }
        default:
            break
        }

        // IsAbstract exists on all type classes (UAVariable has none).
        if node.isAbstract && [.objectType, .variableType, .dataType, .referenceType].contains(node.nodeClass) {
            attrs.append(("IsAbstract", "true"))
        }

        if node.nodeClass == .referenceType && node.symmetric {
            attrs.append(("Symmetric", "true"))
        }

        if (node.nodeClass == .object || node.nodeClass == .view) && node.eventNotifier != 0 {
            attrs.append(("EventNotifier", String(node.eventNotifier)))
        }

        if configuration.includeWriteMasks {
            if node.writeMask != 0 {
                attrs.append(("WriteMask", String(node.writeMask)))
            }
            if node.userWriteMask != 0 {
                attrs.append(("UserWriteMask", String(node.userWriteMask)))
            }
        }
        if !node.symbolicName.isEmpty {
            attrs.append(("SymbolicName", node.symbolicName))
        }
        if !node.releaseStatus.isEmpty && node.releaseStatus != "Released" {
            attrs.append(("ReleaseStatus", node.releaseStatus))
        }
        if node.nodeClass == .method && !node.methodDeclarationId.isEmpty {
            attrs.append(("MethodDeclarationId", node.methodDeclarationId))
        }
        let written = Set(attrs.map(\.0))
        for extra in node.extraAttributes where !written.contains(extra.name) {
            attrs.append((extra.name, extra.value))
        }

        // Open element
        let elementName = node.nodeClass.xmlElementName
        var openTag = "<\(elementName)"
        for (name, value) in attrs {
            openTag += " \(name)=\"\(escapeAttr(value))\""
        }
        openTag += ">"
        xml += line(openTag)
        indent += 1

        // DisplayName / Description: the primary text plus further locales.
        xml += localizedElement("DisplayName", locale: node.displayNameLocale, text: node.displayName)
        for entry in node.additionalDisplayNames {
            xml += localizedElement("DisplayName", locale: entry.locale, text: entry.text)
        }
        if configuration.includeDocumentation {
            if !node.nodeDescription.isEmpty || !node.descriptionLocale.isEmpty {
                xml += localizedElement("Description", locale: node.descriptionLocale, text: node.nodeDescription)
            }
            for entry in node.additionalDescriptions {
                xml += localizedElement("Description", locale: entry.locale, text: entry.text)
            }
        }

        let raw = node.rawElements.filter {
            configuration.includeExtensions || $0.name != "Extensions"
        }
        for element in raw where Self.rawElementsBeforeReferences.contains(element.name) {
            xml += line(element.xml)
        }

        let references = nodeReferences(node)
        if !references.isEmpty {
            xml += buildReferences(references)
        }

        for element in raw where Self.rawElementsAfterReferences.contains(element.name) {
            xml += line(element.xml)
        }

        // InverseName belongs to the UAReferenceType extension, after the base content.
        if node.nodeClass == .referenceType && !node.inverseName.isEmpty {
            xml += line("<InverseName>\(escapeXml(node.inverseName))</InverseName>")
        }
        for element in raw where element.name == "InverseName" {
            xml += line(element.xml)
        }

        // Value for Variables / VariableTypes
        if node.nodeClass == .variable || node.nodeClass == .variableType {
            xml += buildValue(node, derived: derivedInfo.flatMap { info in derivedOwner.map { ($0, info.kind) } })
        }

        // <Definition> for StructuredDataType / Enumeration / OptionSet (UA Part 6 §F.7)
        if node.nodeClass == .dataType {
            if let definition = node.passthroughDefinitionXml {
                xml += line(definition)
            } else if !node.structureFields.isEmpty || node.isUnion {
                xml += buildStructureDefinition(node)
            } else if !node.enumValues.isEmpty {
                xml += buildEnumDefinition(node)
            }
        }

        let handled = Self.rawElementsBeforeReferences.union(Self.rawElementsAfterReferences).union(["InverseName"])
        for element in raw where !handled.contains(element.name) {
            xml += line(element.xml)
        }

        indent -= 1
        xml += line("</\(elementName)>")
        xml += "\n"

        xml += buildSynthesizedChildren(of: node)
        return xml
    }

    private func localizedElement(_ name: String, locale: String, text: String) -> String {
        let localeAttr = locale.isEmpty ? "" : " Locale=\"\(escapeAttr(locale))\""
        return line("<\(name)\(localeAttr)>\(escapeXml(text))</\(name)>")
    }

    /// The node's references plus the ones the exporter owns: exactly one
    /// HasModellingRule for a set `modellingRule`, and the HasProperty links
    /// of a method to its argument properties.
    private func nodeReferences(_ node: NodeSnapshot) -> [ReferenceSnapshot] {
        // An empty target (unfinished reference) would make the file invalid;
        // the validator reports it as an error.
        var all = node.references.filter {
            !suppressedChildren.contains($0.targetNodeId) && !$0.targetNodeId.trimmingCharacters(in: .whitespaces).isEmpty
        }
        if let rule = node.modellingRule {
            // The picker is the single source: replace modelled rule references.
            all.removeAll { $0.isForward && isReference($0.referenceType, 37) }
            all.append(ReferenceSnapshot(referenceType: "HasModellingRule", isForward: true,
                                         targetNodeId: "i=\(rule.nodeIdValue)"))
        }
        // Methods: HasProperty to the argument property nodes — either the
        // existing child nodes or the ones synthesized below (never both).
        if node.nodeClass == .method {
            for (kind, arguments) in [(NodeSetDerivedKind.inputArguments, node.inputArguments),
                                      (NodeSetDerivedKind.outputArguments, node.outputArguments)] {
                let targetId: String
                if let childId = derived.child(kind, of: node.nodeId) {
                    let child = nodesById[childId]
                    let linked = node.references.contains { $0.isForward && $0.targetNodeId == childId }
                        || child?.references.contains { !$0.isForward && $0.targetNodeId == node.nodeId } == true
                    guard !linked else { continue }
                    targetId = childId
                } else {
                    guard !arguments.isEmpty else { continue }
                    targetId = derivedNodeId(for: node, suffix: kind.rawValue)
                    guard !node.references.contains(where: { $0.isForward && $0.targetNodeId == targetId }) else { continue }
                }
                all.append(ReferenceSnapshot(referenceType: "HasProperty", isForward: true, targetNodeId: targetId))
            }
        }
        if let placement = missingPlacementReference(node) { all.append(placement) }
        return all
    }

    /// An instance needs one hierarchical reference that places it; the
    /// ParentNodeId attribute alone does not. Derived like the simulation
    /// server and the C++ generator (NodeSetPlacement): an existing inverse
    /// or forward reference is kept as is (never placed twice); a bare
    /// ParentNodeId gets its reference; a node nothing places goes below
    /// Objects (Views below Views) instead of staying unreachable.
    private func missingPlacementReference(_ node: NodeSnapshot) -> ReferenceSnapshot? {
        guard [.object, .variable, .method, .view].contains(node.nodeClass),
              derived.ownerByChild[node.id] == nil else { return nil }
        switch placer.resolution(of: node) {
        case .placed(let parentId, let referenceType, .parentNodeId):
            let linkedInverse = node.references.contains {
                !$0.isForward && $0.targetNodeId == parentId && placer.isPlacementReference($0.referenceType)
            }
            let linkedForward = nodesById[parentId]?.references.contains {
                $0.isForward && $0.targetNodeId == node.nodeId && placer.isPlacementReference($0.referenceType)
            } ?? false
            guard !linkedInverse && !linkedForward else { return nil }
            return ReferenceSnapshot(referenceType: Self.referenceName(referenceType), isForward: false,
                                     targetNodeId: parentId)
        case .placed, .outsideHierarchy:
            return nil
        case .objectsFallback:
            let fallback = NodeSetPlacement.fallbackPlacement(for: node.nodeClass)
            return ReferenceSnapshot(referenceType: Self.referenceName(fallback.referenceType), isForward: false,
                                     targetNodeId: fallback.parentId)
        }
    }

    /// "i=47" → "HasComponent" (standard names get an alias on export).
    private static func referenceName(_ referenceType: String) -> String {
        NodeSetStandardIds.ns0NumericId(referenceType).flatMap(NodeSetStandardIds.referenceTypeName) ?? referenceType
    }

    /// Standard children the model implies but the set does not contain.
    private func buildSynthesizedChildren(of node: NodeSnapshot) -> String {
        var xml = ""
        // Emit sibling Property nodes for Method arguments (spec-conformant),
        // unless the NodeSet already contains them as regular nodes.
        if node.nodeClass == .method {
            if !node.inputArguments.isEmpty && derived.child(.inputArguments, of: node.nodeId) == nil {
                xml += buildArgumentsPropertyNode(arguments: node.inputArguments, methodNode: node, kind: .inputArguments)
            }
            if !node.outputArguments.isEmpty && derived.child(.outputArguments, of: node.nodeId) == nil {
                xml += buildArgumentsPropertyNode(arguments: node.outputArguments, methodNode: node, kind: .outputArguments)
            }
        }

        guard node.nodeClass == .dataType else { return xml }
        if node.isOptionSet {
            // OptionSet: OptionSetValues (LocalizedText per bit), no EnumStrings/EnumValues.
            if !node.enumValues.isEmpty && derived.child(.optionSetValues, of: node.nodeId) == nil {
                xml += buildPropertyNode(owner: node, kind: .optionSetValues, dataType: "i=21",
                                         arrayLength: optionSetLength(node), value: buildOptionSetValuesValue(node))
            }
        } else if !node.enumValues.isEmpty {
            // Enumeration: EnumStrings when the values are 0…n-1, else EnumValues
            // (a positional EnumStrings would map names to the wrong values).
            let hasStrings = derived.child(.enumStrings, of: node.nodeId).map { !suppressedChildren.contains($0) } ?? false
            let hasValues = derived.child(.enumValues, of: node.nodeId) != nil
            if !hasStrings && !hasValues {
                if NodeSetBuiltinTypeResolver.isContiguousFromZero(node.enumValues) {
                    xml += buildPropertyNode(owner: node, kind: .enumStrings, dataType: "i=21",
                                             arrayLength: node.enumValues.count, value: buildEnumStringsValue(node))
                } else {
                    xml += buildPropertyNode(owner: node, kind: .enumValues, dataType: "i=7594",
                                             arrayLength: node.enumValues.count, value: buildEnumValuesValue(node))
                }
            }
        }

        // Emit Default Binary encoding object for StructuredDataTypes
        // (UA Part 6 §F.7 — required so open62541 and consumers can en/decode
        // ExtensionObjects of this DataType).
        if !node.structureFields.isEmpty && derived.child(.defaultBinary, of: node.nodeId) == nil {
            xml += buildDefaultBinaryEncodingNode(node)
        }
        return xml
    }

    // References

    private func buildReferences(_ references: [ReferenceSnapshot]) -> String {
        var xml = ""
        xml += line("<References>")
        indent += 1

        for ref in references {
            var attrs = "ReferenceType=\"\(escapeAttr(referenceTypeAttr(ref.referenceType)))\""
            if !ref.isForward {
                attrs += " IsForward=\"false\""
            }
            xml += line("<Reference \(attrs)>\(escapeXml(ref.targetNodeId))</Reference>")
        }

        indent -= 1
        xml += line("</References>")
        return xml
    }

    // Values

    private func buildValue(_ node: NodeSnapshot,
                            derived: (owner: NodeSnapshot, kind: NodeSetDerivedKind)?) -> String {
        // Imported standard properties: rebuild the Value from the owner's model
        // so edits to arguments / enum values are exported (structural data,
        // emitted regardless of includeValues, like the synthesized nodes).
        if let derived {
            switch derived.kind {
            case .inputArguments:
                return buildArgumentsValue(derived.owner.inputArguments)
            case .outputArguments:
                return buildArgumentsValue(derived.owner.outputArguments)
            case .enumStrings where !derived.owner.enumValues.isEmpty && !derived.owner.isOptionSet:
                return buildEnumStringsValue(derived.owner)
            case .enumValues where !derived.owner.enumValues.isEmpty && !derived.owner.isOptionSet:
                return buildEnumValuesValue(derived.owner)
            case .optionSetValues where derived.owner.isOptionSet && !derived.owner.enumValues.isEmpty:
                return buildOptionSetValuesValue(derived.owner)
            case .enumValues:
                return ""
            default:
                break
            }
        }

        guard configuration.includeValues else { return "" }

        // Imported value, unchanged since: written verbatim (keeps locales,
        // EUInformation, structures and everything else the model cannot show).
        if let raw = node.passthroughValueXml {
            return line("<Value>") + indented(raw) + line("</Value>")
        }

        guard !node.value.isEmpty else { return "" }

        guard let typeName = NodeSetBuiltinTypeResolver.builtinTypeName(
            for: node.dataType, aliases: aliasIdByName, nodesById: nodesById) else {
            // Custom structures etc. have no built-in XML element: omit instead
            // of writing an invalid <uax:ns=1;i=…> element.
            warnings.append(.init(
                nodeId: node.nodeId, field: "Value",
                message: String(localized: "The value of node \(node.nodeId) was not exported because its data type \(node.dataType) has no built-in representation."),
                severity: .warning))
            return ""
        }

        let allowSemicolon = typeName != "NodeId" && typeName != "ExpandedNodeId"
        let (items, isArray) = NodeSetValueFormat.items(of: node.value, valueRank: node.valueRank,
                                                        isArray: node.valueIsArray, allowSemicolon: allowSemicolon)

        var body = ""
        let savedIndent = indent
        indent += 1
        if typeName == NodeSetBuiltinTypeResolver.range {
            var elements: [(low: String, high: String)] = []
            for item in items {
                guard let range = NodeSetValueFormat.parseRange(item) else {
                    indent = savedIndent
                    warnings.append(.init(
                        nodeId: node.nodeId, field: "Value",
                        message: String(localized: "The value of node \(node.nodeId) was not exported because \(item) is not a valid range (expected low..high)."),
                        severity: .warning))
                    return ""
                }
                elements.append(range)
            }
            if isArray {
                body += line("<uax:ListOfExtensionObject>")
                indent += 1
                for element in elements { body += buildRangeExtensionObject(element) }
                indent -= 1
                body += line("</uax:ListOfExtensionObject>")
            } else if let element = elements.first {
                body += buildRangeExtensionObject(element)
            }
        } else if isArray {
            body += line("<uax:ListOf\(typeName)>")
            indent += 1
            for item in items { body += line(builtinElement(typeName, item)) }
            indent -= 1
            body += line("</uax:ListOf\(typeName)>")
        } else {
            body += line(builtinElement(typeName, items.first ?? ""))
        }
        indent = savedIndent

        return line("<Value>") + body + line("</Value>")
    }

    /// One line of verbatim XML one level deeper.
    private func indented(_ raw: String) -> String {
        indent += 1
        defer { indent -= 1 }
        return line(raw)
    }

    /// One built-in value element in UA Types.xsd form.
    private func builtinElement(_ typeName: String, _ rawText: String) -> String {
        let keepsWhitespace = typeName == "String" || typeName == "LocalizedText"
        let text = keepsWhitespace ? rawText : rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch typeName {
        case "Boolean":
            let normalized = NodeSetXML.bool(text).map { $0 ? "true" : "false" } ?? text.lowercased()
            return "<uax:Boolean>\(escapeXml(normalized))</uax:Boolean>"
        case "Guid":
            return "<uax:Guid><uax:String>\(escapeXml(text))</uax:String></uax:Guid>"
        case "NodeId", "ExpandedNodeId":
            return "<uax:\(typeName)><uax:Identifier>\(escapeXml(text))</uax:Identifier></uax:\(typeName)>"
        case "StatusCode":
            return "<uax:StatusCode><uax:Code>\(escapeXml(text))</uax:Code></uax:StatusCode>"
        case "QualifiedName":
            var namespaceIndex = 0
            var name = text
            if let colon = text.firstIndex(of: ":"), let ns = UInt16(text[text.startIndex..<colon]) {
                namespaceIndex = Int(ns)
                name = String(text[text.index(after: colon)...])
            }
            return "<uax:QualifiedName><uax:NamespaceIndex>\(namespaceIndex)</uax:NamespaceIndex>"
                + "<uax:Name>\(escapeXml(name))</uax:Name></uax:QualifiedName>"
        case "LocalizedText":
            return "<uax:LocalizedText><uax:Text>\(escapeXml(text))</uax:Text></uax:LocalizedText>"
        default:
            return "<uax:\(typeName)>\(escapeXml(text))</uax:\(typeName)>"
        }
    }

    private func buildRangeExtensionObject(_ range: (low: String, high: String)) -> String {
        var xml = line("<uax:ExtensionObject>")
        indent += 1
        xml += line("<uax:TypeId><uax:Identifier>i=885</uax:Identifier></uax:TypeId>")  // Range DefaultXml
        xml += line("<uax:Body>")
        indent += 1
        xml += line("<uax:Range><uax:Low>\(escapeXml(range.low))</uax:Low><uax:High>\(escapeXml(range.high))</uax:High></uax:Range>")
        indent -= 1
        xml += line("</uax:Body>")
        indent -= 1
        xml += line("</uax:ExtensionObject>")
        return xml
    }

    // Method Arguments (spec-conformant)
    //
    // UA Part 6 §F.6 stores Method input/output arguments as separate
    // `UAVariable` Property nodes with:
    //   * BrowseName = "InputArguments" / "OutputArguments" (namespace 0)
    //   * DataType   = i=296 (Argument)
    //   * ValueRank  = 1
    //   * HasTypeDefinition -> i=68 (PropertyType)
    //   * HasModellingRule  -> i=78 (Mandatory)
    //   * HasProperty back-ref to the Method node
    //   * Value: ListOfExtensionObject of Argument structures (TypeId i=297).

    /// Derives a stable NodeId for a synthesized child node based on the
    /// parent NodeId. Numeric parents get an extended string ID so we
    /// never collide with sibling numeric IDs.
    private func derivedNodeId(for parentNode: NodeSnapshot, suffix: String) -> String {
        NodeSetExporter.derivedNodeId(for: parentNode.nodeId, suffix: suffix)
    }

    /// Examples: "ns=1;i=1234" -> "ns=1;s=i_1234_InputArguments",
    /// "ns=1;s=Foo" -> "ns=1;s=Foo_InputArguments".
    static func derivedNodeId(for parent: String, suffix: String) -> String {
        let token = suffix.replacingOccurrences(of: " ", with: "")
        if parent.contains(";s=") || parent.hasPrefix("s=") {
            return "\(parent)_\(token)"
        }
        if let semi = parent.firstIndex(of: ";"),
           let eq = parent[semi...].firstIndex(of: "=") {
            let nsPart = parent[..<semi]                       // "ns=1"
            let idPart = parent[parent.index(after: eq)...]    // "1234"
            return "\(nsPart);s=i_\(idPart)_\(token)"
        }
        // Fallback for malformed parent IDs
        return "\(parent)_\(token)"
    }

    /// Builds a complete `<UAVariable>` Property node that holds the
    /// ExtensionObject list of `Argument` structures.
    private func buildArgumentsPropertyNode(arguments: [ArgumentSnapshot], methodNode: NodeSnapshot,
                                            kind: NodeSetDerivedKind) -> String {
        buildPropertyNode(owner: methodNode, kind: kind, dataType: "i=296",
                          arrayLength: arguments.count, value: buildArgumentsValue(arguments))
    }

    /// Synthesized standard Property (PropertyType, Mandatory, ns=0 BrowseName).
    private func buildPropertyNode(owner: NodeSnapshot, kind: NodeSetDerivedKind, dataType: String,
                                   arrayLength: Int, value: String) -> String {
        let propNodeId = derivedNodeId(for: owner, suffix: kind.rawValue)

        var xml = ""
        var openTag = "<UAVariable"
        openTag += " NodeId=\"\(escapeAttr(propNodeId))\""
        openTag += " BrowseName=\"\(kind.rawValue)\""     // ns=0 standard name
        openTag += " ParentNodeId=\"\(escapeAttr(owner.nodeId))\""
        openTag += " DataType=\"\(dataType)\""
        openTag += " ValueRank=\"1\""
        openTag += " ArrayDimensions=\"\(arrayLength)\""
        openTag += ">"
        xml += line(openTag)
        indent += 1

        xml += line("<DisplayName>\(kind.rawValue)</DisplayName>")

        // References: HasProperty back-ref + HasTypeDefinition PropertyType + HasModellingRule Mandatory
        xml += line("<References>")
        indent += 1
        xml += line("<Reference ReferenceType=\"\(referenceTypeAttr("HasProperty"))\" IsForward=\"false\">\(escapeXml(owner.nodeId))</Reference>")
        xml += line("<Reference ReferenceType=\"\(referenceTypeAttr("HasTypeDefinition"))\">i=68</Reference>")
        xml += line("<Reference ReferenceType=\"\(referenceTypeAttr("HasModellingRule"))\">i=78</Reference>")
        indent -= 1
        xml += line("</References>")

        xml += value

        indent -= 1
        xml += line("</UAVariable>")
        xml += "\n"
        return xml
    }

    /// `<Value><uax:ListOfExtensionObject>` with one Argument per entry.
    private func buildArgumentsValue(_ arguments: [ArgumentSnapshot]) -> String {
        var xml = line("<Value>")
        indent += 1
        xml += line("<uax:ListOfExtensionObject>")
        indent += 1
        for arg in arguments {
            xml += buildArgument(arg)
        }
        indent -= 1
        xml += line("</uax:ListOfExtensionObject>")
        indent -= 1
        xml += line("</Value>")
        return xml
    }

    // DataType Definitions

    /// Builds `<Definition Name="...">` with `<Field>` entries for a StructuredDataType.
    private func buildStructureDefinition(_ node: NodeSnapshot) -> String {
        var xml = ""
        var defOpen = "<Definition Name=\"\(escapeAttr(node.browseName))\""
        if node.isUnion {
            defOpen += " IsUnion=\"true\""
        }
        defOpen += ">"
        xml += line(defOpen)
        indent += 1
        for field in node.structureFields {
            let dt = dataTypeNodeId(field.dataType)
            var fieldTag = "<Field"
            fieldTag += " Name=\"\(escapeAttr(field.name))\""
            fieldTag += " DataType=\"\(escapeAttr(dt))\""
            if field.valueRank != -1 {
                fieldTag += " ValueRank=\"\(field.valueRank)\""
            }
            if !field.arrayDimensions.isEmpty {
                fieldTag += " ArrayDimensions=\"\(escapeAttr(field.arrayDimensions))\""
            }
            // IsOptional has no meaning in a union (UA Part 3 §8.48).
            if field.isOptional && !node.isUnion {
                fieldTag += " IsOptional=\"true\""
            }
            if field.fieldDescription.isEmpty {
                fieldTag += " />"
                xml += line(fieldTag)
            } else {
                fieldTag += ">"
                xml += line(fieldTag)
                indent += 1
                xml += line("<Description>\(escapeXml(field.fieldDescription))</Description>")
                indent -= 1
                xml += line("</Field>")
            }
        }
        indent -= 1
        xml += line("</Definition>")
        return xml
    }

    /// `<Definition>` with `<Field Name Value>` entries for an Enumeration, or
    /// with `IsOptionSet="true"` and Value = bit position for an OptionSet.
    private func buildEnumDefinition(_ node: NodeSnapshot) -> String {
        var xml = ""
        let optionSet = node.isOptionSet ? " IsOptionSet=\"true\"" : ""
        xml += line("<Definition Name=\"\(escapeAttr(node.browseName))\"\(optionSet)>")
        indent += 1
        for entry in node.enumValues {
            if entry.valueDescription.isEmpty {
                xml += line("<Field Name=\"\(escapeAttr(entry.name))\" Value=\"\(entry.value)\" />")
            } else {
                xml += line("<Field Name=\"\(escapeAttr(entry.name))\" Value=\"\(entry.value)\">")
                indent += 1
                xml += line("<Description>\(escapeXml(entry.valueDescription))</Description>")
                indent -= 1
                xml += line("</Field>")
            }
        }
        indent -= 1
        xml += line("</Definition>")
        return xml
    }

    private func buildEnumStringsValue(_ node: NodeSnapshot) -> String {
        localizedTextListValue(node.enumValues.map(\.name))
    }

    /// OptionSetValues: one LocalizedText per bit up to the highest used bit;
    /// unused bits are empty texts (UA Part 5 §12.2.11).
    private func buildOptionSetValuesValue(_ node: NodeSnapshot) -> String {
        var names = Array(repeating: "", count: optionSetLength(node))
        for entry in node.enumValues where entry.value >= 0 && entry.value < Int64(names.count) {
            names[Int(entry.value)] = entry.name
        }
        return localizedTextListValue(names)
    }

    private func optionSetLength(_ node: NodeSnapshot) -> Int {
        let highest = node.enumValues.map(\.value).filter { $0 >= 0 && $0 < 64 }.max() ?? -1
        return Int(highest) + 1
    }

    private func localizedTextListValue(_ texts: [String]) -> String {
        var xml = line("<Value>")
        indent += 1
        xml += line("<uax:ListOfLocalizedText>")
        indent += 1
        for text in texts {
            xml += line("<uax:LocalizedText><uax:Locale></uax:Locale><uax:Text>\(escapeXml(text))</uax:Text></uax:LocalizedText>")
        }
        indent -= 1
        xml += line("</uax:ListOfLocalizedText>")
        indent -= 1
        xml += line("</Value>")
        return xml
    }

    /// EnumValues value: ListOfExtensionObject of EnumValueType. In NodeSet
    /// XML the TypeId is the *Default XML* encoding i=7616 (i=8251 is binary).
    private func buildEnumValuesValue(_ node: NodeSnapshot) -> String {
        var xml = line("<Value>")
        indent += 1
        xml += line("<uax:ListOfExtensionObject>")
        indent += 1
        for entry in node.enumValues {
            xml += line("<uax:ExtensionObject>")
            indent += 1
            xml += line("<uax:TypeId>")
            indent += 1
            xml += line("<uax:Identifier>i=7616</uax:Identifier>")  // EnumValueType Default XML
            indent -= 1
            xml += line("</uax:TypeId>")
            xml += line("<uax:Body>")
            indent += 1
            xml += line("<uax:EnumValueType>")
            indent += 1
            xml += line("<uax:Value>\(entry.value)</uax:Value>")
            xml += line("<uax:DisplayName>")
            indent += 1
            xml += line("<uax:Locale></uax:Locale>")
            xml += line("<uax:Text>\(escapeXml(entry.name))</uax:Text>")
            indent -= 1
            xml += line("</uax:DisplayName>")
            xml += line("<uax:Description>")
            indent += 1
            xml += line("<uax:Locale></uax:Locale>")
            xml += line("<uax:Text>\(escapeXml(entry.valueDescription))</uax:Text>")
            indent -= 1
            xml += line("</uax:Description>")
            indent -= 1
            xml += line("</uax:EnumValueType>")
            indent -= 1
            xml += line("</uax:Body>")
            indent -= 1
            xml += line("</uax:ExtensionObject>")
        }
        indent -= 1
        xml += line("</uax:ListOfExtensionObject>")
        indent -= 1
        xml += line("</Value>")
        return xml
    }

    /// Default Binary encoding Object for a StructuredDataType. Without this
    /// node open62541 cannot bind a `UA_DataType`'s `binaryEncodingId`, and
    /// clients cannot round-trip the structure via ExtensionObjects.
    /// BrowseName "Default Binary" is a standard name in namespace 0.
    private func buildDefaultBinaryEncodingNode(_ node: NodeSnapshot) -> String {
        let encNodeId = derivedNodeId(for: node, suffix: "DefaultBinary")

        var xml = ""
        var openTag = "<UAObject"
        openTag += " NodeId=\"\(escapeAttr(encNodeId))\""
        openTag += " BrowseName=\"Default Binary\""
        openTag += " ParentNodeId=\"\(escapeAttr(node.nodeId))\""
        openTag += " SymbolicName=\"DefaultBinary\""
        openTag += ">"
        xml += line(openTag)
        indent += 1

        xml += line("<DisplayName>Default Binary</DisplayName>")
        xml += line("<References>")
        indent += 1
        // HasEncoding back-ref from the encoding object to its parent DataType.
        xml += line("<Reference ReferenceType=\"\(referenceTypeAttr("HasEncoding"))\" IsForward=\"false\">\(escapeXml(node.nodeId))</Reference>")
        // HasTypeDefinition points at DataTypeEncodingType (i=76).
        xml += line("<Reference ReferenceType=\"\(referenceTypeAttr("HasTypeDefinition"))\">i=76</Reference>")
        indent -= 1
        xml += line("</References>")

        indent -= 1
        xml += line("</UAObject>")
        xml += "\n"
        return xml
    }

    private func buildArgument(_ argument: ArgumentSnapshot) -> String {
        var xml = ""

        xml += line("<uax:ExtensionObject>")
        indent += 1
        xml += line("<uax:TypeId>")
        indent += 1
        xml += line("<uax:Identifier>i=297</uax:Identifier>") // Argument Default XML
        indent -= 1
        xml += line("</uax:TypeId>")
        xml += line("<uax:Body>")
        indent += 1
        xml += line("<uax:Argument>")
        indent += 1

        xml += line("<uax:Name>\(escapeXml(argument.name))</uax:Name>")

        // DataType as NodeId
        xml += line("<uax:DataType>")
        indent += 1
        xml += line("<uax:Identifier>\(escapeXml(dataTypeNodeId(argument.dataType)))</uax:Identifier>")
        indent -= 1
        xml += line("</uax:DataType>")

        xml += line("<uax:ValueRank>\(argument.valueRank)</uax:ValueRank>")

        if !argument.arrayDimensions.isEmpty {
            xml += line("<uax:ArrayDimensions>")
            indent += 1
            let dims = argument.arrayDimensions.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            for dim in dims {
                xml += line("<uax:UInt32>\(escapeXml(dim))</uax:UInt32>")
            }
            indent -= 1
            xml += line("</uax:ArrayDimensions>")
        } else {
            xml += line("<uax:ArrayDimensions />")
        }

        if !argument.description.isEmpty {
            xml += line("<uax:Description>")
            indent += 1
            xml += line("<uax:Text>\(escapeXml(argument.description))</uax:Text>")
            indent -= 1
            xml += line("</uax:Description>")
        }

        indent -= 1
        xml += line("</uax:Argument>")
        indent -= 1
        xml += line("</uax:Body>")
        indent -= 1
        xml += line("</uax:ExtensionObject>")

        return xml
    }

    // Helper Methods

    private func line(_ content: String) -> String {
        if configuration.prettyPrint {
            let indentStr = String(repeating: configuration.indentation, count: indent)
            return "\(indentStr)\(content)\n"
        } else {
            return content
        }
    }

    /// Escape character data. Characters that are not allowed in XML 1.0
    /// (C0 controls except TAB/LF/CR, U+FFFE, U+FFFF) are dropped; CR is
    /// written as a character reference so parsers do not normalize it away.
    private func escapeXml(_ string: String) -> String {
        escape(string, attribute: false)
    }

    /// Escape an attribute value; TAB/LF/CR become character references so
    /// attribute-value normalization does not turn them into spaces.
    private func escapeAttr(_ string: String) -> String {
        escape(string, attribute: true)
    }

    private func escape(_ string: String, attribute: Bool) -> String {
        var out = ""
        out.unicodeScalars.reserveCapacity(string.unicodeScalars.count)
        for scalar in string.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            case "\r": out += "&#13;"
            case "\n": if attribute { out += "&#10;" } else { out.unicodeScalars.append(scalar) }
            case "\t": if attribute { out += "&#9;" } else { out.unicodeScalars.append(scalar) }
            default:
                if scalar.value < 0x20 || scalar.value == 0xFFFE || scalar.value == 0xFFFF {
                    continue  // not representable in XML 1.0
                }
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private func formatDateTime(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    // Statistics

    private func calculateStatistics(_ snapshot: NodeSetSnapshot, xml: String,
                                     aliasCount: Int) -> NodeSetExportResult.ExportStatistics {
        var nodesByClass: [String: Int] = [:]
        var totalReferences = 0

        for node in snapshot.nodes {
            nodesByClass[node.nodeClass.rawValue, default: 0] += 1
            totalReferences += node.references.count
        }

        return NodeSetExportResult.ExportStatistics(
            totalNodes: snapshot.nodes.count,
            nodesByClass: nodesByClass,
            totalReferences: totalReferences,
            namespacesCount: snapshot.namespaces.count,
            aliasesCount: aliasCount,
            fileSize: xml.utf8.count
        )
    }
}

// Convenience Extension

extension EditableNodeSet {
    /// Export to NodeSet2.xml format with default configuration
    func exportToXML() -> String {
        NodeSetExporter().export(self).xml
    }

    /// Export to NodeSet2.xml format with custom configuration
    func exportToXML(configuration: NodeSetExportConfiguration) -> String {
        NodeSetExporter(configuration: configuration).export(self).xml
    }

    /// Export to file
    func exportToFile(at url: URL, configuration: NodeSetExportConfiguration = .default) throws {
        try NodeSetExporter(configuration: configuration).exportToFile(self, url: url)
    }

    /// Export off the main actor: the state is snapshotted here, the XML is
    /// built on the concurrent executor. Cancellable.
    func exportInBackground(configuration: NodeSetExportConfiguration = .default) async throws -> NodeSetExportResult {
        try await NodeSetExporter.exportInBackground(snapshot(), configuration: configuration)
    }
}
