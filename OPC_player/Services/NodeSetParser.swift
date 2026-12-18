//
//  NodeSetParser.swift
//  OPC_player
//
//  Parser for OPC UA NodeSet2.xml files
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

/// Parser for OPC UA NodeSet2.xml files.
/// `nonisolated` opts the whole type out of the project's default MainActor
/// isolation so the parse (and the XMLParser delegate callbacks) can run on
/// the concurrent executor. The instance holds mutable per-parse state, so
/// callers must use a fresh instance per import (never share one across
/// concurrent parses); under that contract it is `@unchecked Sendable`.
nonisolated final class NodeSetParser: NSObject, XMLParserDelegate, @unchecked Sendable {

    // Types

    struct ParsedNodeSet: Sendable, Identifiable {
        /// Identity of this import (two files with the same name stay distinct).
        var id = UUID()
        /// Namespace table of the file WITHOUT ns=0: element k is the URI of `ns=k+1`.
        let namespaceUris: [String]
        let models: [UAModel]
        let nodes: [UANode]
        let aliases: [String: String]
        /// Aliases in file order (the dictionary above loses the order).
        var aliasList: [ParsedAlias] = []
        let parseDate: Date
        let sourceFile: String
        /// Full file URL (nil for string input), used to replace a re-imported file.
        var sourceURL: URL?
        /// Raw `<Extensions>` element of the NodeSet, kept for the round trip.
        var extensionsXml: String?
        /// Non-fatal problems, e.g. values that cannot be represented in the model.
        var warnings: [ParseWarning] = []
        /// Node count per namespace index (computed once at parse time).
        var nodesByNamespace: [Int: Int] = [:]
        /// Node count per node class (computed once at parse time).
        var nodesByClass: [String: Int] = [:]

        var totalNodeCount: Int { nodes.count }
    }

    struct ParsedAlias: Sendable, Hashable {
        let name: String
        let nodeId: String
    }

    struct ParseWarning: Sendable, Hashable {
        let nodeId: String?
        let message: String
        /// true: the content is kept verbatim for the export but is not editable;
        /// false: the content was dropped.
        var isPassthrough = false
    }

    struct UAModel: Identifiable, Sendable {
        let id = UUID()
        let modelUri: String
        let version: String?
        let publicationDate: String?
        let requiredModels: [RequiredModel]
        /// XmlSchemaUri, ModelVersion, AccessRestrictions, … (written back unchanged).
        var extraAttributes: [NodeSetXMLAttribute] = []
    }

    struct RequiredModel: Identifiable, Sendable {
        let id = UUID()
        let modelUri: String
        let version: String?
        let publicationDate: String?
        var extraAttributes: [NodeSetXMLAttribute] = []
    }

    struct ParsedArgument: Sendable {
        let name: String
        let dataType: String
        let valueRank: Int
        let description: String
        var arrayDimensions: String = ""
    }

    /// One `<Field>` of a structured DataType `<Definition>`.
    struct ParsedStructureField: Sendable, Hashable {
        let name: String
        let dataType: String
        let valueRank: Int
        let arrayDimensions: String
        let isOptional: Bool
        let description: String
    }

    /// One enumeration value (from `<Definition>`, EnumValues or EnumStrings);
    /// for an OptionSet the value is the bit position.
    struct ParsedEnumValue: Sendable, Hashable {
        let name: String
        let value: Int64
        let description: String
    }

    struct UANode: Identifiable, Sendable {
        let id: String
        let nodeId: String
        let browseName: String
        let displayName: String
        let description: String?
        let nodeClass: String
        let parentNodeId: String?
        let dataType: String?
        /// Value in the editor's string representation (see `NodeSetValueFormat`).
        let value: String?
        let references: [UAReference]
        let accessLevel: UInt8?
        let valueRank: Int?
        let isAbstract: Bool
        let symmetric: Bool?
        let inverseName: String?
        // Method signature, parsed from the InputArguments/OutputArguments
        // Property variables (mutated in a post-pass after the full parse).
        var inputArguments: [ParsedArgument] = []
        var outputArguments: [ParsedArgument] = []
        // Additional attributes.
        var arrayDimensions: String?
        var userAccessLevel: UInt8?
        var historizing: Bool = false
        var minimumSamplingInterval: Double?
        var eventNotifier: UInt8?
        var writeMask: UInt32?
        var userWriteMask: UInt32?
        var symbolicName: String?
        var releaseStatus: String?
        var methodDeclarationId: String?
        /// Attributes without a dedicated field, sorted by name.
        var extraAttributes: [NodeSetXMLAttribute] = []
        /// All DisplayName / Description entries with their locales (first = primary).
        var displayNames: [NodeSetLocalizedEntry] = []
        var descriptions: [NodeSetLocalizedEntry] = []
        /// Child elements without a dedicated field (Category, Documentation,
        /// RolePermissions, Extensions, …) as XML.
        var rawElements: [NodeSetRawElement] = []
        /// `<Value>` content and `<Definition>` element as XML (verbatim export).
        var rawValueXml: String?
        var rawDefinitionXml: String?
        /// The value was a ListOf… (matters for ValueRank -2 / -3).
        var valueIsArray: Bool = false
        // DataType definition (structure fields or enumeration values).
        var hasDefinition: Bool = false
        var structureFields: [ParsedStructureField] = []
        var enumValues: [ParsedEnumValue] = []
        var isUnion: Bool = false
        var isOptionSet: Bool = false
    }

    struct UAReference: Identifiable, Sendable {
        let id = UUID()
        let referenceType: String
        let isForward: Bool
        let targetNodeId: String
    }

    enum ParseError: LocalizedError {
        case fileNotFound
        case invalidXML
        case inputTooLarge
        case cannotRead(String)
        case xmlSyntax(line: Int, column: Int, detail: String?)
        case unknown
        case parsingFailed(String)

        var errorDescription: String? {
            switch self {
            case .fileNotFound: return String(localized: "NodeSet file not found")
            case .invalidXML: return String(localized: "Invalid XML format")
            case .inputTooLarge: return String(localized: "NodeSet is too large to import safely")
            case .cannotRead(let reason): return String(localized: "Cannot read the NodeSet file: \(reason)")
            case .xmlSyntax(let line, let column, let detail):
                // The libxml2 detail is English; it is appended as a hint only.
                let location = String(localized: "XML error in line \(line), column \(column)")
                guard let detail, !detail.isEmpty else { return location }
                return "\(location): \(detail)"
            case .unknown: return String(localized: "The NodeSet could not be parsed for an unknown reason.")
            case .parsingFailed(let msg): return String(localized: "Parsing failed: \(msg)")
            }
        }
    }

    /// Minimal element tree for a captured subtree (`<Value>`, `<Definition>`,
    /// unknown node children, `<Extensions>`).
    private nonisolated struct Fragment {
        /// Local name (prefix stripped), used for interpretation.
        let name: String
        /// Name as written in the file (with prefix), used for serialization.
        let qualifiedName: String
        let attributes: [String: String]
        var children: [Fragment] = []
        var text = ""

        func child(_ name: String) -> Fragment? { children.first { $0.name == name } }
        var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private nonisolated enum CaptureKind {
        case value, definition
        /// Unknown child element of a node, kept as XML.
        case nodeElement
        /// `<Extensions>` of the NodeSet itself.
        case nodeSetExtensions
    }

    private nonisolated struct DefinitionResult {
        var fields: [ParsedStructureField] = []
        var enumValues: [ParsedEnumValue] = []
        var isUnion = false
        var isOptionSet = false
    }

    // Properties

    private var namespaceUris: [String] = []
    private var models: [UAModel] = []
    private var nodes: [UANode] = []
    private var aliases: [String: String] = [:]
    private var aliasList: [ParsedAlias] = []
    private var warnings: [ParseWarning] = []
    private var extensionsXml: String?

    private var currentText: String = ""
    private var depth = 0
    /// Namespace declarations in scope: (depth of the declaring element, prefix, URI).
    private var namespaceScopes: [(depth: Int, prefix: String, uri: String)] = []

    // Header sections
    private var inNamespaceUris = false
    private var inAliases = false
    private var inModels = false
    private var currentAliasAttributes: [String: String] = [:]
    private var currentModelAttributes: [String: String] = [:]
    private var currentRequiredModelAttributes: [String: String] = [:]
    private var currentRequiredModels: [RequiredModel] = []

    // Current node
    private var inNode = false
    private var nodeDepth = -1
    private var nodeElementName = ""
    private var currentNodeAttributes: [String: String] = [:]
    private var currentReferences: [UAReference] = []
    private var currentReferenceAttributes: [String: String] = [:]
    private var inReferences = false
    private var nodeDisplayNames: [NodeSetLocalizedEntry] = []
    private var nodeDescriptions: [NodeSetLocalizedEntry] = []
    private var currentLocale = ""
    private var nodeInverseName: String?
    private var currentValue: String?
    private var currentValueIsArray = false
    private var currentRawValue: String?
    private var currentDefinition: DefinitionResult?
    private var currentRawDefinition: String?
    private var currentRawElements: [NodeSetRawElement] = []
    private var pendingArguments: [ParsedArgument]?
    private var pendingEnumValues: [ParsedEnumValue]?
    private var pendingLocalizedTexts: [String]?

    // Subtree capture
    private var capture: CaptureKind?
    private var captureStack: [Fragment] = []
    /// Prefix → URI in scope where the current capture started.
    private var captureScope: [String: String] = [:]

    /// methodNodeId → (input, output) arguments, attached in a post-pass.
    private var methodArgs: [String: (input: [ParsedArgument], output: [ParsedArgument])] = [:]
    /// DataType NodeId → values of its EnumValues / EnumStrings / OptionSetValues properties.
    private var enumValuesByParent: [String: [ParsedEnumValue]] = [:]
    private var enumStringsByParent: [String: [String]] = [:]
    private var optionSetValuesByParent: [String: [String]] = [:]

    private var sourceFile: String = ""
    private var sourceURL: URL?
    private var parseError: Error?
    private var elementCount = 0
    private var wasCancelled = false

    /// Built-in scalar element names whose value maps onto the string model.
    private static let scalarBuiltinTypes: Set<String> = [
        "Boolean", "SByte", "Byte", "Int16", "UInt16", "Int32", "UInt32", "Int64", "UInt64",
        "Float", "Double", "String", "DateTime", "Guid", "ByteString", "NodeId",
        "ExpandedNodeId", "StatusCode", "QualifiedName", "LocalizedText"
    ]

    private static let nodeElements: Set<String> = [
        "UAObjectType", "UAObject", "UAVariable", "UAVariableType",
        "UAMethod", "UADataType", "UAReferenceType", "UAView"
    ]

    /// Node attributes with a dedicated field; all others go to `extraAttributes`.
    private static let modeledAttributes: Set<String> = [
        "NodeId", "BrowseName", "ParentNodeId", "DataType", "ValueRank", "ArrayDimensions",
        "AccessLevel", "UserAccessLevel", "IsAbstract", "Symmetric", "Historizing",
        "MinimumSamplingInterval", "EventNotifier", "WriteMask", "UserWriteMask",
        "SymbolicName", "ReleaseStatus", "MethodDeclarationId"
    ]

    /// Prefixes the exporter declares on its root element (no re-declaration needed).
    private static let exportRootNamespaces: [String: String] = [
        "": "http://opcfoundation.org/UA/2011/03/UANodeSet.xsd",
        "uax": "http://opcfoundation.org/UA/2008/02/Types.xsd",
        "xsi": "http://www.w3.org/2001/XMLSchema-instance",
        "xsd": "http://www.w3.org/2001/XMLSchema"
    ]

    /// Local element name without the namespace prefix (parser runs with
    /// shouldProcessNamespaces = false, so names are qualified like "uax:Name").
    private nonisolated func localName(_ name: String) -> String {
        if let colon = name.lastIndex(of: ":") { return String(name[name.index(after: colon)...]) }
        return name
    }

    /// BrowseName without a leading "<ns>:" prefix.
    private nonisolated static func localBrowseName(_ browseName: String) -> String {
        NodeSetXML.localBrowseName(browseName)
    }

    // Parsing

    /// Defensive upper bound on input size (defense-in-depth against
    /// oversized-input DoS). Far larger than any realistic NodeSet2.xml.
    private static let maxInputBytes = 512 * 1024 * 1024  // 512 MB

    /// Elements between two cancellation checks.
    private static let cancellationCheckInterval = 2000

    /// Reads and parses the file on the concurrent executor, so neither the
    /// (up to 512 MB) file read nor the XML parse blocks the caller's actor.
    /// Cancelling the calling task aborts the parse with `CancellationError`.
    @concurrent
    func parse(fileURL: URL) async throws -> ParsedNodeSet {
        // Start security-scoped access for sandboxed apps
        let didStartAccess = fileURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                fileURL.stopAccessingSecurityScopedResource()
            }
        }

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw ParseError.fileNotFound
        }

        // Refuse absurdly large files before reading them into memory.
        if let fileSize = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           fileSize > Self.maxInputBytes {
            throw ParseError.inputTooLarge
        }

        resetState()
        sourceFile = fileURL.lastPathComponent
        sourceURL = fileURL

        let data: Data
        do {
            // Mapped (local volumes only) instead of copying the whole file.
            data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        } catch {
            throw ParseError.cannotRead(error.localizedDescription)
        }
        try Task.checkCancellation()
        return try parseData(data)
    }

    @concurrent
    func parse(xmlString: String) async throws -> ParsedNodeSet {
        guard let data = xmlString.data(using: .utf8) else {
            throw ParseError.invalidXML
        }
        guard data.count <= Self.maxInputBytes else {
            throw ParseError.inputTooLarge
        }
        try Task.checkCancellation()
        // Reset parser state so stale results from a prior parse cannot leak in.
        resetState()
        sourceFile = "String Input"
        return try parseData(data)
    }

    /// Build an XMLParser configured identically on both parse paths and
    /// hardened for untrusted input.
    private nonisolated func makeParser(data: Data) -> XMLParser {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        // Harden against XXE: never resolve external entities from untrusted input.
        parser.shouldResolveExternalEntities = false
        return parser
    }

    /// Synchronous XML parse; the caller resets state first.
    private nonisolated func parseData(_ data: Data) throws -> ParsedNodeSet {
        let parser = makeParser(data: data)
        let succeeded = parser.parse()
        // abortParsing() reports an error too; cancellation takes precedence.
        if wasCancelled { throw CancellationError() }
        guard succeeded else {
            throw parseError ?? ParseError.unknown
        }
        let finalNodes = finalizeNodes(nodes)
        var byNamespace: [Int: Int] = [:]
        var byClass: [String: Int] = [:]
        for node in finalNodes {
            byNamespace[NodeSetStandardIds.namespaceIndex(ofNodeId: node.nodeId) ?? 0, default: 0] += 1
            byClass[node.nodeClass, default: 0] += 1
        }
        return ParsedNodeSet(
            namespaceUris: namespaceUris,
            models: models,
            nodes: finalNodes,
            aliases: aliases,
            aliasList: aliasList,
            parseDate: Date(),
            sourceFile: sourceFile,
            sourceURL: sourceURL,
            extensionsXml: extensionsXml,
            warnings: warnings,
            nodesByNamespace: byNamespace,
            nodesByClass: byClass
        )
    }

    private func resetState() {
        namespaceUris = []
        models = []
        nodes = []
        aliases = [:]
        aliasList = []
        warnings = []
        extensionsXml = nil
        currentText = ""
        depth = 0
        namespaceScopes = []
        inNamespaceUris = false
        inAliases = false
        inModels = false
        currentAliasAttributes = [:]
        currentModelAttributes = [:]
        currentRequiredModelAttributes = [:]
        currentRequiredModels = []
        resetNodeState()
        capture = nil
        captureStack = []
        captureScope = [:]
        methodArgs = [:]
        enumValuesByParent = [:]
        enumStringsByParent = [:]
        optionSetValuesByParent = [:]
        sourceURL = nil
        parseError = nil
        elementCount = 0
        wasCancelled = false
    }

    private func resetNodeState() {
        inNode = false
        nodeDepth = -1
        nodeElementName = ""
        currentNodeAttributes = [:]
        currentReferences = []
        currentReferenceAttributes = [:]
        inReferences = false
        nodeDisplayNames = []
        nodeDescriptions = []
        currentLocale = ""
        nodeInverseName = nil
        currentValue = nil
        currentValueIsArray = false
        currentRawValue = nil
        currentDefinition = nil
        currentRawDefinition = nil
        currentRawElements = []
        pendingArguments = nil
        pendingEnumValues = nil
        pendingLocalizedTexts = nil
    }

    /// Attach method arguments and property-based enum values (post-pass).
    private nonisolated func finalizeNodes(_ nodes: [UANode]) -> [UANode] {
        nodes.map { node in
            var copy = node
            if node.nodeClass == "Method", let args = methodArgs[node.nodeId] {
                copy.inputArguments = args.input
                copy.outputArguments = args.output
            }
            // Legacy NodeSets describe enumerations only via properties.
            if node.nodeClass == "DataType", !node.hasDefinition {
                if let values = enumValuesByParent[node.nodeId], !values.isEmpty {
                    copy.enumValues = values
                } else if let names = enumStringsByParent[node.nodeId], !names.isEmpty {
                    copy.enumValues = names.enumerated().map {
                        ParsedEnumValue(name: $0.element, value: Int64($0.offset), description: "")
                    }
                } else if let names = optionSetValuesByParent[node.nodeId], !names.isEmpty {
                    // OptionSetValues: index = bit position, empty entries are unused bits.
                    copy.isOptionSet = true
                    copy.enumValues = names.enumerated().compactMap {
                        $0.element.isEmpty ? nil : ParsedEnumValue(name: $0.element, value: Int64($0.offset), description: "")
                    }
                }
            }
            return copy
        }
    }

    // XMLParserDelegate

    nonisolated func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String : String] = [:]) {
        depth += 1
        elementCount += 1
        if elementCount % Self.cancellationCheckInterval == 0, Task.isCancelled {
            wasCancelled = true
            parser.abortParsing()
            return
        }
        for (key, uri) in attributeDict where key == "xmlns" || key.hasPrefix("xmlns:") {
            namespaceScopes.append((depth, key == "xmlns" ? "" : String(key.dropFirst(6)), uri))
        }
        let name = localName(elementName)

        if capture != nil {
            captureStack.append(Fragment(name: name, qualifiedName: elementName, attributes: attributeDict))
            return
        }
        currentText = ""

        if inNode {
            if depth == nodeDepth + 1 {
                switch name {
                case "Value":
                    startCapture(.value, name: name, qualifiedName: elementName, attributes: attributeDict)
                case "Definition":
                    startCapture(.definition, name: name, qualifiedName: elementName, attributes: attributeDict)
                case "References":
                    inReferences = true
                case "DisplayName", "Description":
                    currentLocale = attributeDict["Locale"] ?? ""
                case "InverseName" where nodeInverseName == nil:
                    break
                default:
                    // Category, Documentation, RolePermissions, Extensions,
                    // further InverseNames, … are kept verbatim.
                    startCapture(.nodeElement, name: name, qualifiedName: elementName, attributes: attributeDict)
                }
            } else if inReferences && depth == nodeDepth + 2 && name == "Reference" {
                currentReferenceAttributes = attributeDict
            }
            return
        }

        switch name {
        case "NamespaceUris":
            inNamespaceUris = true
        case "Aliases":
            inAliases = true
        case "Models":
            inModels = true
        case "Model":
            currentModelAttributes = attributeDict
            currentRequiredModels = []
        case "RequiredModel":
            currentRequiredModelAttributes = attributeDict
        case "Alias":
            if inAliases { currentAliasAttributes = attributeDict }
        case "Extensions" where depth == 2:
            startCapture(.nodeSetExtensions, name: name, qualifiedName: elementName, attributes: attributeDict)
        default:
            if Self.nodeElements.contains(name) {
                resetNodeState()
                inNode = true
                nodeDepth = depth
                nodeElementName = name
                currentNodeAttributes = attributeDict
            }
        }
    }

    private nonisolated func startCapture(_ kind: CaptureKind, name: String, qualifiedName: String,
                                          attributes: [String: String]) {
        capture = kind
        // Scope of the parent: declarations on the captured element itself are
        // part of its attributes. A <Value> is not written itself, only its
        // children, so its own declarations belong to their scope.
        let ownDeclarationsInScope = kind == .value
        var scope: [String: String] = [:]
        for entry in namespaceScopes where entry.depth < depth || (ownDeclarationsInScope && entry.depth == depth) {
            scope[entry.prefix] = entry.uri
        }
        captureScope = scope
        captureStack = [Fragment(name: name, qualifiedName: qualifiedName, attributes: attributes)]
    }

    nonisolated func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capture != nil, !captureStack.isEmpty {
            captureStack[captureStack.count - 1].text += string
        } else {
            currentText += string
        }
    }

    nonisolated func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        self.parser(parser, foundCharacters: String(decoding: CDATABlock, as: UTF8.self))
    }

    nonisolated func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        defer {
            namespaceScopes.removeAll { $0.depth == depth }
            depth -= 1
        }
        let name = localName(elementName)

        if let kind = capture {
            guard let finished = captureStack.popLast() else {
                capture = nil
                return
            }
            if captureStack.isEmpty {
                capture = nil
                finishCapture(kind, finished)
            } else {
                captureStack[captureStack.count - 1].children.append(finished)
            }
            return
        }

        let trimmedText = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if inNode {
            if depth == nodeDepth {
                finishNode()
            } else if depth == nodeDepth + 1 {
                // Only direct children: nested Description/DisplayName elements
                // (e.g. inside Extensions) must not overwrite node attributes.
                switch name {
                case "DisplayName":
                    nodeDisplayNames.append(NodeSetLocalizedEntry(locale: currentLocale, text: trimmedText))
                case "Description":
                    nodeDescriptions.append(NodeSetLocalizedEntry(locale: currentLocale, text: trimmedText))
                case "InverseName": if nodeInverseName == nil { nodeInverseName = trimmedText }
                case "References": inReferences = false
                default: break
                }
            } else if inReferences && depth == nodeDepth + 2 && name == "Reference" {
                currentReferences.append(UAReference(
                    referenceType: currentReferenceAttributes["ReferenceType"] ?? "",
                    // xs:boolean, default true.
                    isForward: NodeSetXML.bool(currentReferenceAttributes["IsForward"]) ?? true,
                    targetNodeId: trimmedText
                ))
            }
            currentText = ""
            return
        }

        switch name {
        case "NamespaceUris":
            inNamespaceUris = false
        case "Uri":
            if inNamespaceUris { namespaceUris.append(trimmedText) }
        case "Aliases":
            inAliases = false
        case "Alias":
            if inAliases, let aliasName = currentAliasAttributes["Alias"] {
                if aliases[aliasName] == nil { aliasList.append(ParsedAlias(name: aliasName, nodeId: trimmedText)) }
                aliases[aliasName] = trimmedText
            }
        case "Models":
            inModels = false
        case "RequiredModel":
            // Separate attribute storage: RequiredModel must not clobber the
            // enclosing Model's ModelUri/Version.
            currentRequiredModels.append(RequiredModel(
                modelUri: currentRequiredModelAttributes["ModelUri"] ?? "",
                version: currentRequiredModelAttributes["Version"],
                publicationDate: currentRequiredModelAttributes["PublicationDate"],
                extraAttributes: Self.extraModelAttributes(currentRequiredModelAttributes)
            ))
        case "Model":
            if inModels {
                models.append(UAModel(
                    modelUri: currentModelAttributes["ModelUri"] ?? "",
                    version: currentModelAttributes["Version"],
                    publicationDate: currentModelAttributes["PublicationDate"],
                    requiredModels: currentRequiredModels,
                    extraAttributes: Self.extraModelAttributes(currentModelAttributes)
                ))
            }
        default:
            break
        }
        currentText = ""
    }

    /// Model / RequiredModel attributes without a dedicated field, sorted by name.
    private nonisolated static func extraModelAttributes(_ attributes: [String: String]) -> [NodeSetXMLAttribute] {
        attributes
            .filter { key, _ in
                !["ModelUri", "Version", "PublicationDate"].contains(key)
                    && key != "xmlns" && !key.hasPrefix("xmlns:")
            }
            .map { NodeSetXMLAttribute(name: $0.key, value: $0.value) }
            .sorted { $0.name < $1.name }
    }

    private nonisolated func finishCapture(_ kind: CaptureKind, _ fragment: Fragment) {
        switch kind {
        case .value:
            currentRawValue = fragment.children.map { serialize($0, root: true) }.joined()
            interpretValue(fragment)
        case .definition:
            currentRawDefinition = serialize(fragment, root: true)
            interpretDefinition(fragment)
        case .nodeElement:
            currentRawElements.append(NodeSetRawElement(name: fragment.name, xml: serialize(fragment, root: true)))
        case .nodeSetExtensions:
            extensionsXml = serialize(fragment, root: true)
        }
    }

    nonisolated func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        // libxml2 often reports follow-up errors; the first one is the cause.
        guard self.parseError == nil, !wasCancelled else { return }
        let detail = (parseError as NSError).userInfo["NSXMLParserErrorMessage"] as? String
        self.parseError = ParseError.xmlSyntax(
            line: parser.lineNumber, column: parser.columnNumber,
            detail: detail?.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // Fragment serialization

    /// XML text of a captured element. On the root, prefixes used inside the
    /// fragment but declared on an ancestor in the source file are declared
    /// again (unless the exporter's root element already declares them the
    /// same way), so the fragment stays valid when written elsewhere.
    private nonisolated func serialize(_ fragment: Fragment, root: Bool) -> String {
        var attributes = fragment.attributes
        if root {
            for prefix in usedPrefixes(fragment) {
                let key = prefix.isEmpty ? "xmlns" : "xmlns:\(prefix)"
                guard attributes[key] == nil, let uri = captureScope[prefix],
                      Self.exportRootNamespaces[prefix] != uri else { continue }
                attributes[key] = uri
            }
        }
        var xml = "<\(fragment.qualifiedName)"
        let ordered = attributes.sorted { lhs, rhs in
            let lhsNs = lhs.key.hasPrefix("xmlns"), rhsNs = rhs.key.hasPrefix("xmlns")
            return lhsNs != rhsNs ? lhsNs : lhs.key < rhs.key
        }
        for (key, value) in ordered {
            xml += " \(key)=\"\(Self.escape(value, attribute: true))\""
        }
        let text = fragment.children.isEmpty || !fragment.trimmed.isEmpty ? fragment.text : ""
        if fragment.children.isEmpty && text.isEmpty {
            return xml + " />"
        }
        xml += ">" + Self.escape(text, attribute: false)
        for child in fragment.children {
            xml += serialize(child, root: false)
        }
        return xml + "</\(fragment.qualifiedName)>"
    }

    private nonisolated func usedPrefixes(_ fragment: Fragment) -> Set<String> {
        func prefix(_ qualified: String) -> String {
            guard let colon = qualified.firstIndex(of: ":") else { return "" }
            return String(qualified[..<colon])
        }
        var result: Set<String> = [prefix(fragment.qualifiedName)]
        for key in fragment.attributes.keys where key.contains(":") && !key.hasPrefix("xmlns") {
            result.insert(prefix(key))
        }
        for child in fragment.children {
            result.formUnion(usedPrefixes(child))
        }
        return result
    }

    private nonisolated static func escape(_ text: String, attribute: Bool) -> String {
        var out = ""
        out.unicodeScalars.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"" where attribute: out += "&quot;"
            case "\r": out += "&#13;"
            case "\n" where attribute: out += "&#10;"
            case "\t" where attribute: out += "&#9;"
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    // Node completion

    private nonisolated func finishNode() {
        let attrs = currentNodeAttributes
        let nodeId = attrs["NodeId"] ?? ""
        let browseName = attrs["BrowseName"] ?? ""
        let localBrowseName = Self.localBrowseName(browseName)
        let nodeClass = nodeElementName.hasPrefix("UA") ? String(nodeElementName.dropFirst(2)) : nodeElementName

        if nodeClass == "Variable", let parentId = propertyParentId() {
            if let args = pendingArguments,
               localBrowseName == "InputArguments" || localBrowseName == "OutputArguments" {
                var entry = methodArgs[parentId] ?? ([], [])
                if localBrowseName == "InputArguments" { entry.input = args } else { entry.output = args }
                methodArgs[parentId] = entry
            } else if pendingArguments != nil {
                warn(String(localized: "The value of node \(nodeId) uses the type \("Argument") outside a method; it is kept unchanged but cannot be edited."),
                     passthrough: true)
            }
            if let values = pendingEnumValues, localBrowseName == "EnumValues" {
                enumValuesByParent[parentId] = values
            }
            if let names = pendingLocalizedTexts {
                if localBrowseName == "EnumStrings" { enumStringsByParent[parentId] = names }
                if localBrowseName == "OptionSetValues" { optionSetValuesByParent[parentId] = names }
            }
        }

        let primaryDisplayName = nodeDisplayNames.first?.text
        var node = UANode(
            id: nodeId.isEmpty ? UUID().uuidString : nodeId,
            nodeId: nodeId,
            browseName: browseName,
            displayName: primaryDisplayName ?? Self.localBrowseName(browseName),
            description: nodeDescriptions.first?.text,
            nodeClass: nodeClass,
            parentNodeId: attrs["ParentNodeId"],
            dataType: attrs["DataType"],
            value: currentValue,
            references: currentReferences,
            accessLevel: attrs["AccessLevel"].flatMap { UInt8($0) },
            valueRank: attrs["ValueRank"].flatMap { Int($0) },
            isAbstract: NodeSetXML.bool(attrs["IsAbstract"]) ?? false,
            symmetric: NodeSetXML.bool(attrs["Symmetric"]),
            inverseName: nodeInverseName
        )
        node.arrayDimensions = attrs["ArrayDimensions"]
        node.userAccessLevel = attrs["UserAccessLevel"].flatMap { UInt8($0) }
        node.historizing = NodeSetXML.bool(attrs["Historizing"]) ?? false
        node.minimumSamplingInterval = attrs["MinimumSamplingInterval"].flatMap { Double($0) }
        node.eventNotifier = attrs["EventNotifier"].flatMap { UInt8($0) }
        node.writeMask = attrs["WriteMask"].flatMap { UInt32($0) }
        node.userWriteMask = attrs["UserWriteMask"].flatMap { UInt32($0) }
        node.symbolicName = attrs["SymbolicName"]
        node.releaseStatus = attrs["ReleaseStatus"]
        node.methodDeclarationId = attrs["MethodDeclarationId"]
        node.extraAttributes = attrs
            .filter { !Self.modeledAttributes.contains($0.key) && !$0.key.hasPrefix("xmlns") }
            .sorted { $0.key < $1.key }
            .map { NodeSetXMLAttribute(name: $0.key, value: $0.value) }
        node.displayNames = nodeDisplayNames
        node.descriptions = nodeDescriptions
        node.rawElements = currentRawElements
        node.rawValueXml = currentRawValue
        node.rawDefinitionXml = currentRawDefinition
        node.valueIsArray = currentValueIsArray
        if let definition = currentDefinition {
            node.hasDefinition = true
            node.structureFields = definition.fields
            node.enumValues = definition.enumValues
            node.isUnion = definition.isUnion
            node.isOptionSet = definition.isOptionSet
        }
        nodes.append(node)
        resetNodeState()
    }

    /// Owner of a property node: ParentNodeId, else inverse HasProperty, else any inverse reference.
    private nonisolated func propertyParentId() -> String? {
        if let parent = currentNodeAttributes["ParentNodeId"], !parent.isEmpty { return parent }
        let inverse = currentReferences.filter { !$0.isForward }
        if let hasProperty = inverse.first(where: { isReference($0.referenceType, numericId: 46, name: "HasProperty") }) {
            return hasProperty.targetNodeId
        }
        return inverse.first?.targetNodeId
    }

    private nonisolated func isReference(_ referenceType: String, numericId: Int, name: String) -> Bool {
        let resolved = aliases[referenceType] ?? referenceType
        return resolved == name || resolved == "i=\(numericId)" || resolved == "ns=0;i=\(numericId)"
    }

    private nonisolated func warn(_ message: String, passthrough: Bool = false) {
        warnings.append(ParseWarning(nodeId: currentNodeAttributes["NodeId"], message: message,
                                     isPassthrough: passthrough))
    }

    private nonisolated func warnUnsupportedValue(_ nodeId: String, type: String) {
        warn(String(localized: "The value of node \(nodeId) uses the type \(type), which the editor cannot show; it is kept unchanged on export."),
             passthrough: true)
    }

    // Value interpretation

    private nonisolated func interpretValue(_ root: Fragment) {
        guard let element = root.children.first else { return }
        let nodeId = currentNodeAttributes["NodeId"] ?? ""

        switch element.name {
        case "ExtensionObject":
            interpretExtensionObjects([element], isList: false)
        case "ListOfExtensionObject":
            interpretExtensionObjects(element.children.filter { $0.name == "ExtensionObject" }, isList: true)
        default:
            if element.name.hasPrefix("ListOf") {
                let itemType = String(element.name.dropFirst("ListOf".count))
                guard Self.scalarBuiltinTypes.contains(itemType) else {
                    warnUnsupportedValue(nodeId, type: element.name)
                    return
                }
                let items = element.children.filter { $0.name == itemType }.map(Self.scalarText)
                if itemType == "LocalizedText" { pendingLocalizedTexts = items }
                storeList(items)
            } else if Self.scalarBuiltinTypes.contains(element.name) {
                storeScalar(Self.scalarText(element))
            } else {
                warnUnsupportedValue(nodeId, type: element.name)
            }
        }
    }

    private nonisolated var currentValueRank: Int {
        currentNodeAttributes["ValueRank"].flatMap { Int($0) } ?? -1
    }

    private nonisolated func storeScalar(_ text: String) {
        // Stored verbatim; ValueRank -2/-3 use `valueIsArray` instead of a
        // quoting convention, so a comma in a scalar never makes it a list.
        currentValue = text
        currentValueIsArray = false
    }

    private nonisolated func storeList(_ items: [String]) {
        guard !items.isEmpty || currentValueRank != -1 else { return }
        guard currentValueRank != -1 else {
            let nodeId = currentNodeAttributes["NodeId"] ?? ""
            warn(String(localized: "The array value of node \(nodeId) does not match its scalar ValueRank; it is kept unchanged but cannot be edited."),
                 passthrough: true)
            return
        }
        currentValueIsArray = true
        guard !items.isEmpty else { return }
        currentValue = NodeSetValueFormat.joinList(items)
    }

    /// Text of a built-in scalar element in the model's string representation.
    private nonisolated static func scalarText(_ element: Fragment) -> String {
        switch element.name {
        case "String":
            return element.text
        case "LocalizedText":
            // The Locale is kept by the raw value passthrough, not in the string model.
            return element.child("Text")?.text ?? ""
        case "ByteString":
            return element.text.filter { !$0.isWhitespace }
        case "Guid":
            return (element.child("String") ?? element).trimmed
        case "NodeId", "ExpandedNodeId":
            return (element.child("Identifier") ?? element).trimmed
        case "StatusCode":
            return (element.child("Code") ?? element).trimmed
        case "QualifiedName":
            let ns = Int(element.child("NamespaceIndex")?.trimmed ?? "") ?? 0
            let name = element.child("Name")?.text ?? ""
            return ns == 0 && !name.contains(":") ? name : "\(ns):\(name)"
        default:
            return element.trimmed
        }
    }

    private nonisolated func interpretExtensionObjects(_ objects: [Fragment], isList: Bool) {
        let nodeId = currentNodeAttributes["NodeId"] ?? ""
        var arguments: [ParsedArgument] = []
        var enumValues: [ParsedEnumValue] = []
        var ranges: [String] = []

        for object in objects {
            guard let body = object.child("Body")?.children.first else {
                let typeId = object.child("TypeId")?.child("Identifier")?.trimmed ?? "ExtensionObject"
                warnUnsupportedValue(nodeId, type: typeId)
                return
            }
            switch body.name {
            case "Argument":
                arguments.append(Self.parseArgument(body))
            case "EnumValueType":
                enumValues.append(ParsedEnumValue(
                    name: body.child("DisplayName")?.child("Text")?.text ?? "",
                    value: Int64(body.child("Value")?.trimmed ?? "") ?? Int64(enumValues.count),
                    description: body.child("Description")?.child("Text")?.text ?? ""
                ))
            case "Range":
                let low = body.child("Low")?.trimmed ?? ""
                let high = body.child("High")?.trimmed ?? ""
                guard Double(low) != nil, Double(high) != nil else {
                    warnUnsupportedValue(nodeId, type: "Range")
                    return
                }
                ranges.append(NodeSetValueFormat.formatRange(low: low, high: high))
            default:
                // EUInformation, custom structures, …: kept verbatim (raw value).
                warnUnsupportedValue(nodeId, type: body.name)
                return
            }
        }

        let kinds = [!arguments.isEmpty, !enumValues.isEmpty, !ranges.isEmpty].filter { $0 }.count
        guard kinds <= 1 else {
            warnUnsupportedValue(nodeId, type: "ExtensionObject")
            return
        }
        if !arguments.isEmpty {
            pendingArguments = arguments
        } else if !enumValues.isEmpty {
            pendingEnumValues = enumValues
        } else if !ranges.isEmpty {
            if isList { storeList(ranges) } else { storeScalar(ranges[0]) }
        }
    }

    private nonisolated static func parseArgument(_ body: Fragment) -> ParsedArgument {
        let dimensions = body.child("ArrayDimensions")?.children
            .filter { $0.name == "UInt32" }
            .map(\.trimmed)
            .joined(separator: ",") ?? ""
        return ParsedArgument(
            name: body.child("Name")?.trimmed ?? "",
            dataType: body.child("DataType")?.child("Identifier")?.trimmed ?? "",
            valueRank: Int(body.child("ValueRank")?.trimmed ?? "") ?? -1,
            description: body.child("Description")?.child("Text")?.text ?? "",
            arrayDimensions: dimensions
        )
    }

    // Definition interpretation

    private nonisolated func interpretDefinition(_ root: Fragment) {
        let fields = root.children.filter { $0.name == "Field" }
        var result = DefinitionResult()
        result.isUnion = NodeSetXML.bool(root.attributes["IsUnion"]) ?? false

        if NodeSetXML.bool(root.attributes["IsOptionSet"]) == true {
            // Field Value = bit position (UA Part 6 §F.12).
            result.isOptionSet = true
            result.enumValues = fields.enumerated().map { index, field in
                ParsedEnumValue(
                    name: field.attributes["Name"] ?? "",
                    value: field.attributes["Value"].flatMap { Int64($0) } ?? Int64(index),
                    description: field.child("Description")?.trimmed ?? ""
                )
            }
            currentDefinition = result
            return
        }

        let subtypeOfEnumeration = currentReferences.contains {
            !$0.isForward && isReference($0.referenceType, numericId: 45, name: "HasSubtype")
                && isReference($0.targetNodeId, numericId: 29, name: "Enumeration")
        }
        let isEnumeration = subtypeOfEnumeration || fields.contains { $0.attributes["Value"] != nil }

        if isEnumeration {
            result.enumValues = fields.enumerated().map { index, field in
                ParsedEnumValue(
                    name: field.attributes["Name"] ?? "",
                    value: field.attributes["Value"].flatMap { Int64($0) } ?? Int64(index),
                    description: field.child("Description")?.trimmed ?? ""
                )
            }
        } else {
            result.fields = fields.map { field in
                ParsedStructureField(
                    name: field.attributes["Name"] ?? "",
                    dataType: field.attributes["DataType"] ?? "i=24",
                    valueRank: field.attributes["ValueRank"].flatMap { Int($0) } ?? -1,
                    arrayDimensions: field.attributes["ArrayDimensions"] ?? "",
                    isOptional: NodeSetXML.bool(field.attributes["IsOptional"]) ?? false,
                    description: field.child("Description")?.trimmed ?? ""
                )
            }
        }
        currentDefinition = result
    }
}

// Value String Format

/// String encoding of NodeSet values in the editor model (`EditableNode.value`).
/// Scalars are plain text; arrays are comma separated. Array elements that
/// contain a separator, a quote or edge whitespace are double-quoted with
/// CSV-style `""` escaping, so parse → export round-trips losslessly.
/// A Range value is written as `low..high`.
nonisolated enum NodeSetValueFormat {

    static func quoteIfNeeded(_ item: String) -> String {
        let needsQuotes = item.isEmpty
            || item.contains(",") || item.contains(";") || item.contains("\"")
            || item.first?.isWhitespace == true || item.last?.isWhitespace == true
        guard needsQuotes else { return item }
        return "\"" + item.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    static func joinList(_ items: [String]) -> String {
        items.map(quoteIfNeeded).joined(separator: ", ")
    }

    /// Split an array value. Quoted elements are kept verbatim (also when
    /// empty); unquoted elements are trimmed and dropped when empty.
    /// `allowSemicolon` = false for NodeId arrays, where ";" is part of the id.
    static func splitList(_ value: String, allowSemicolon: Bool = true) -> [String] {
        var items: [String] = []
        var current = ""
        var inQuotes = false
        var wasQuoted = false
        let chars = Array(value)
        var index = 0

        func flush() {
            let item = wasQuoted ? current : current.trimmingCharacters(in: .whitespaces)
            if wasQuoted || !item.isEmpty { items.append(item) }
            current = ""
            wasQuoted = false
        }

        while index < chars.count {
            let char = chars[index]
            if inQuotes {
                if char == "\"" {
                    if index + 1 < chars.count, chars[index + 1] == "\"" {
                        current.append("\"")
                        index += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    current.append(char)
                }
            } else if char == "," || (allowSemicolon && char == ";") {
                flush()
            } else if char == "\"" && !wasQuoted
                        && current.trimmingCharacters(in: .whitespaces).isEmpty {
                current = ""
                inQuotes = true
                wasQuoted = true
            } else if wasQuoted {
                // Only whitespace is expected after a closing quote.
                if !char.isWhitespace { current.append(char) }
            } else {
                current.append(char)
            }
            index += 1
        }
        if inQuotes { wasQuoted = true }
        if wasQuoted || !current.trimmingCharacters(in: .whitespaces).isEmpty { flush() }
        return items
    }

    /// Whether a value is a list: ranks >= 0 always, -1 never, -2/-3
    /// (Any / ScalarOrOneDimension) per the node's explicit flag.
    static func isArray(valueRank: Int, flag: Bool) -> Bool {
        if valueRank >= 0 { return true }
        if valueRank == -1 { return false }
        return flag
    }

    /// Elements of a value; a scalar is one element taken verbatim.
    static func items(of value: String, valueRank: Int, isArray flag: Bool,
                      allowSemicolon: Bool) -> (items: [String], isArray: Bool) {
        guard isArray(valueRank: valueRank, flag: flag) else { return ([value], false) }
        return (splitList(value, allowSemicolon: allowSemicolon), true)
    }

    static func formatRange(low: String, high: String) -> String {
        "\(low)..\(high)"
    }

    /// Split `low..high`; both parts are validated as finite numbers and
    /// returned as written (keeps the exact text for round-trips).
    static func parseRange(_ value: String) -> (low: String, high: String)? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard let separator = trimmed.range(of: "..") else { return nil }
        let low = trimmed[..<separator.lowerBound].trimmingCharacters(in: .whitespaces)
        let high = trimmed[separator.upperBound...].trimmingCharacters(in: .whitespaces)
        guard let lowValue = Double(low), let highValue = Double(high),
              lowValue.isFinite, highValue.isFinite else { return nil }
        return (low, high)
    }
}

// Import Helpers

nonisolated enum NodeSetImportSupport {
    static let opcUaNamespaceUri = NodeSetStandardIds.opcUaNamespaceUri

    /// Full namespace table (index = namespace index): ns=0 plus the file's URIs.
    static func namespaceTable(_ fileUris: [String]) -> [String] {
        [opcUaNamespaceUri] + fileUris
    }
}

extension EditableNodeSet {
    /// Editable set for an imported NodeSet: definitions, extra attributes,
    /// verbatim XML parts, modelling rules and a namespace table whose indices
    /// match the file's `ns=` values.
    static func imported(from parsed: NodeSetParser.ParsedNodeSet) -> EditableNodeSet {
        EditableNodeSet(from: parsed)
    }
}

// NodeSet View Model with Full Navigation Support

@MainActor
@Observable
final class NodeSetViewModel {
    var parsedNodeSets: [NodeSetParser.ParsedNodeSet] = []
    var selectedNodeSet: NodeSetParser.ParsedNodeSet? {
        didSet {
            guard oldValue?.id != selectedNodeSet?.id else { return }
            rebuildNodeIndex()
            resetNavigation()
        }
    }
    var selectedNode: NodeSetParser.UANode?
    var isLoading = false
    var errorMessage: String?
    var searchText: String = ""
    var filterNodeClass: String?
    var filterNamespaceIndex: Int?

    // Navigation history
    var navigationHistory: [NodeSetParser.UANode] = []
    var historyIndex: Int = -1
    var navigationPath: [NodeSetParser.UANode] = []

    /// NodeId → node of the selected set (first wins for duplicate NodeIds).
    @ObservationIgnored private var nodeIndex: [String: NodeSetParser.UANode] = [:]

    // Computed Properties

    /// Namespace table of the selected set; the index is the `ns=` value.
    var namespaceTable: [String] {
        NodeSetImportSupport.namespaceTable(selectedNodeSet?.namespaceUris ?? [])
    }

    var filteredNodes: [NodeSetParser.UANode] {
        guard let nodeSet = selectedNodeSet else { return [] }

        var nodes = nodeSet.nodes

        if let filter = filterNodeClass {
            nodes = nodes.filter { $0.nodeClass == filter }
        }

        if let nsIndex = filterNamespaceIndex {
            nodes = nodes.filter { NodeSetStandardIds.namespaceIndex(ofNodeId: $0.nodeId) == nsIndex }
        }

        if !searchText.isEmpty {
            let search = searchText.lowercased()
            nodes = nodes.filter {
                $0.displayName.lowercased().contains(search) ||
                $0.browseName.lowercased().contains(search) ||
                $0.nodeId.lowercased().contains(search)
            }
        }

        return nodes
    }

    var availableNodeClasses: [String] {
        guard let nodeSet = selectedNodeSet else { return [] }
        return nodeSet.nodesByClass.keys.sorted()
    }

    var hasActiveFilters: Bool {
        filterNodeClass != nil || filterNamespaceIndex != nil || !searchText.isEmpty
    }

    var canGoBack: Bool {
        historyIndex > 0
    }

    var canGoForward: Bool {
        historyIndex < navigationHistory.count - 1
    }

    // Import

    /// Import a file. Re-importing the same file replaces its entry (and
    /// selects it) instead of adding a second one with the same name.
    func importNodeSet(from url: URL) async {
        guard !isLoading else { return }  // Reentrancy guard: no overlapping imports.
        isLoading = true
        errorMessage = nil

        do {
            // Fresh parser per import — it holds mutable parse state, so sharing
            // one instance across imports would race.
            let parser = NodeSetParser()
            let nodeSet = try await parser.parse(fileURL: url)
            let key = Self.fileKey(url)
            if let index = parsedNodeSets.firstIndex(where: { $0.sourceURL.map(Self.fileKey) == key }) {
                parsedNodeSets[index] = nodeSet
            } else {
                parsedNodeSets.append(nodeSet)
            }
            selectedNodeSet = nodeSet
        } catch is CancellationError {
            // Cancelled by the user: nothing to report.
        } catch {
            errorMessage = error.localizedDescription
        }

        isLoading = false
    }

    private static func fileKey(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Remove an imported set from the browser (frees its memory).
    func closeNodeSet(id: UUID) {
        guard let index = parsedNodeSets.firstIndex(where: { $0.id == id }) else { return }
        parsedNodeSets.remove(at: index)
        if selectedNodeSet?.id == id {
            selectedNodeSet = parsedNodeSets.indices.contains(index)
                ? parsedNodeSets[index] : parsedNodeSets.last
        }
    }

    func select(id: UUID) {
        guard let nodeSet = parsedNodeSets.first(where: { $0.id == id }) else { return }
        selectedNodeSet = nodeSet
    }

    private func resetNavigation() {
        selectedNode = nil
        navigationHistory = []
        historyIndex = -1
        navigationPath = []
        clearFilters()
    }

    private func rebuildNodeIndex() {
        nodeIndex = Dictionary((selectedNodeSet?.nodes ?? []).map { ($0.nodeId, $0) },
                               uniquingKeysWith: { first, _ in first })
    }

    // Node Selection & Navigation

    func selectNode(_ node: NodeSetParser.UANode) {
        selectedNode = node

        if historyIndex < navigationHistory.count - 1 {
            navigationHistory = Array(navigationHistory.prefix(historyIndex + 1))
        }

        if navigationHistory.last?.id != node.id {
            navigationHistory.append(node)
            historyIndex = navigationHistory.count - 1
        }

        buildNavigationPath(for: node)
    }

    func navigateToNode(_ node: NodeSetParser.UANode) {
        selectNode(node)
    }

    func navigateToNodeId(_ nodeId: String) {
        let resolvedId = resolveAlias(nodeId)

        if let node = findNode(byId: resolvedId) {
            selectNode(node)
        } else if let node = findNode(byId: nodeId) {
            selectNode(node)
        }
    }

    func goBack() {
        guard canGoBack else { return }
        historyIndex -= 1
        selectedNode = navigationHistory[historyIndex]
        if let node = selectedNode {
            buildNavigationPath(for: node)
        }
    }

    func goForward() {
        guard canGoForward else { return }
        historyIndex += 1
        selectedNode = navigationHistory[historyIndex]
        if let node = selectedNode {
            buildNavigationPath(for: node)
        }
    }

    // Filtering

    func filterByNamespace(_ index: Int) {
        filterNamespaceIndex = index
        filterNodeClass = nil
        searchText = ""
    }

    /// Filter on the namespace of a model URI; false when the URI is not in
    /// the namespace table (nothing changes then).
    @discardableResult
    func filterByModelUri(_ modelUri: String) -> Bool {
        guard let index = namespaceTable.firstIndex(of: modelUri) else { return false }
        filterByNamespace(index)
        return true
    }

    func clearFilters() {
        filterNodeClass = nil
        filterNamespaceIndex = nil
        searchText = ""
    }

    // Quick Navigation

    func navigateToRootTypes() {
        filterNodeClass = "ObjectType"
        filterNamespaceIndex = nil
        searchText = ""
    }

    func navigateToDataTypes() {
        filterNodeClass = "DataType"
        filterNamespaceIndex = nil
        searchText = ""
    }

    func navigateToReferenceTypes() {
        filterNodeClass = "ReferenceType"
        filterNamespaceIndex = nil
        searchText = ""
    }

    // Lookup Functions

    func findNode(byId nodeId: String) -> NodeSetParser.UANode? {
        nodeIndex[nodeId]
    }

    func nodesInNamespace(_ index: Int) -> Int {
        selectedNodeSet?.nodesByNamespace[index] ?? 0
    }

    func resolveAlias(_ value: String) -> String {
        guard let nodeSet = selectedNodeSet else { return value }
        return nodeSet.aliases[value] ?? value
    }

    /// True when `referenceType` (alias name, standard name or NodeId) is
    /// the ns=0 reference type `numericId`.
    func isReference(_ referenceType: String, _ numericId: UInt32) -> Bool {
        NodeSetStandardIds.isReferenceType(referenceType, numericId, aliases: selectedNodeSet?.aliases ?? [:])
    }

    /// Readable name of a DataType / ReferenceType / node given as alias,
    /// name or NodeId: the alias name, a node of the file, or the ns=0 name.
    func typeLabel(_ value: String) -> String {
        guard let nodeSet = selectedNodeSet else { return value }
        if nodeSet.aliases[value] != nil { return value }
        if !NodeSetStandardIds.isNodeId(value) { return value }
        if let alias = aliasNamesById[value] { return alias }
        if let node = findNode(byId: value), !node.displayName.isEmpty { return node.displayName }
        if let id = NodeSetStandardIds.ns0NumericId(value) {
            if let name = NodeSetStandardIds.referenceTypeName(id) { return name }
            if let name = NodeSetStandardIds.dataTypes.first(where: { $0.value == id })?.key { return name }
        }
        return value
    }

    /// NodeId → alias name of the selected set (first alias wins).
    private var aliasNamesById: [String: String] {
        var names: [String: String] = [:]
        for alias in selectedNodeSet?.aliasList ?? [] where names[alias.nodeId] == nil {
            names[alias.nodeId] = alias.name
        }
        return names
    }

    // Private Helpers

    /// Parent lookup order: composition before organization before subtyping.
    private static let parentReferencePriority: [UInt32] = [47, 46, 49, 35, 48, 36, 45]

    /// Breadcrumb from the top-most local ancestor to `node`. The parent is
    /// the ParentNodeId, else the inverse hierarchical reference with the
    /// highest priority (names, aliases and `i=` forms are all recognized).
    private func buildNavigationPath(for node: NodeSetParser.UANode) {
        let aliases = selectedNodeSet?.aliases ?? [:]
        var path: [NodeSetParser.UANode] = []
        var visited = Set<String>()
        var currentNode: NodeSetParser.UANode? = node

        while let current = currentNode, visited.insert(current.nodeId).inserted, path.count < 20 {
            path.append(current)
            if let parentId = current.parentNodeId, !parentId.isEmpty, let parent = findNode(byId: parentId) {
                currentNode = parent
                continue
            }
            let inverse = current.references.filter { !$0.isForward }
            let parentRef = Self.parentReferencePriority.lazy.compactMap { id in
                inverse.first { NodeSetStandardIds.referenceNumericId($0.referenceType, aliases: aliases) == id }
            }.first
            currentNode = parentRef.flatMap { findNode(byId: resolveAlias($0.targetNodeId)) }
        }
        navigationPath = path.reversed()
    }
}
