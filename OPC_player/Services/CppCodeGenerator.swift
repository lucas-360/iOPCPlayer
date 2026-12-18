//
//  CppCodeGenerator.swift
//  OPC_player
//
//  C++ Code Generator for OPC UA NodeSet implementation
//  Generates a ready-to-build CMake project for the open62541 1.4 server SDK
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

// Code Generation Configuration

/// Generator options. The output targets open62541 1.4 (C API, C++ wrapper
/// code); other SDKs are not offered because their code would not compile.
nonisolated struct CppCodeGeneratorConfiguration: Sendable, Hashable {
    /// C++ standard to use
    var cppStandard: CppStandard = .cpp17

    /// Include header guards
    var includeHeaderGuards: Bool = true

    /// Include namespace wrapping
    var wrapInNamespace: Bool = true

    /// Namespace name for generated code (sanitized to a C++ identifier)
    var namespaceName: String = "OpcUa"

    /// Include documentation comments
    var includeDocumentation: Bool = true

    /// Generate CMakeLists.txt
    var generateCMakeLists: Bool = true

    /// Generate method callback stubs
    var generateMethodCallbacks: Bool = true

    /// Generate node creation functions
    var generateNodeCreation: Bool = true

    /// Generate type definitions
    var generateTypeDefinitions: Bool = true

    /// Display name of the only supported target.
    static let targetDescription = "open62541 1.4 (C/C++)"

    enum CppStandard: String, CaseIterable, Sendable {
        case cpp14 = "C++14"
        case cpp17 = "C++17"
        case cpp20 = "C++20"
        case cpp23 = "C++23"

        var flag: String {
            switch self {
            case .cpp14: return "-std=c++14"
            case .cpp17: return "-std=c++17"
            case .cpp20: return "-std=c++20"
            case .cpp23: return "-std=c++23"
            }
        }
    }

    static let `default` = CppCodeGeneratorConfiguration()
}

// Generated Code Result

nonisolated struct CppCodeGeneratorResult: Sendable {
    let headerFile: GeneratedFile
    let sourceFile: GeneratedFile
    let cmakeFile: GeneratedFile?
    let additionalFiles: [GeneratedFile]
    let statistics: GenerationStatistics
    /// Things the user has to know (namespaces that need their own NodeSet, …).
    var warnings: [String] = []
    /// Callback function names the method file must define (for re-export checks).
    var methodCallbackNames: [String] = []

    var allFiles: [GeneratedFile] {
        [headerFile, sourceFile] + (cmakeFile.map { [$0] } ?? []) + additionalFiles
    }

    struct GeneratedFile: Sendable {
        let filename: String
        let content: String
        let fileSize: Int
        /// Meant to be edited by the user (method implementations, main.cpp,
        /// CMakeLists.txt):
        /// a re-export never overwrites an existing, modified copy.
        let isUserOwned: Bool

        init(filename: String, content: String, isUserOwned: Bool = false) {
            self.filename = filename
            self.content = content
            self.fileSize = content.utf8.count
            self.isUserOwned = isUserOwned
        }
    }

    struct GenerationStatistics: Sendable {
        let totalMethods: Int
        let totalTypes: Int
        let totalVariables: Int
        let totalObjects: Int
        let linesOfCode: Int
    }
}

// C++ Code Generator
//
// Security invariant: user-controlled text (BrowseNames, descriptions, values,
// NodeIds, namespace URIs, model/namespace names) reaches the generated code
// only as (a) identifiers built by `identifierBase` from [A-Za-z0-9_],
// (b) string literals through `escapeString` / `cByteLiteral`, (c) comments
// through `escapeComment`, or (d) numbers re-formatted from parsed values.
//
// Node creation follows the open62541 nodeset compiler: every node is added
// with UA_Server_addNode_begin (ReferenceTypes are finished right away), then
// all remaining references (HasModellingRule, extra parents, non-hierarchical
// references) are added, then the nodes are finished children first.
// open62541 then finds the modeled children by BrowseName instead of adding
// duplicate mandatory children of the type definition.

/// Not thread-safe: use one instance per generation. `generateInBackground`
/// runs off the main actor.
nonisolated final class CppCodeGenerator {

    private let configuration: CppCodeGeneratorConfiguration
    private var indent: Int = 0

    /// O(1) NodeId → node lookup (first node wins for duplicate NodeIds).
    private var nodeIndex: [String: NodeSnapshot] = [:]
    private var aliases: [String: String] = [:]
    /// Nodes emitted this run: unique by NodeId, without the InputArguments /
    /// OutputArguments properties that the method's finish step adds (with
    /// their modeled NodeIds).
    private var nodes: [NodeSnapshot] = []
    private var emittedIds: Set<String> = []
    private var skippedDuplicateCount = 0
    private var derived = NodeSetDerivedChildren(nodes: [], nodesById: [:])
    /// Placement rules shared with the XML exporter (and the simulation planner's order).
    private var placer = NodeSetPlacement(nodes: [], nodesById: [:], aliases: [:])
    /// parentId → child NodeIds (placement parents), for type-declaration ordering.
    private var childrenByParent: [String: [String]] = [:]
    private var typeDescendantsCache: [String: [String]] = [:]
    /// Namespace table sorted by index (index 0 = OPC UA).
    private var namespaceTable: [NamespaceSnapshot] = []
    private var namespaceCount = 1
    private var warnings: [String] = []
    /// Local BrowseName → NodeId of the DataTypes in the set.
    private var localDataTypeIds: [String: String] = [:]
    /// Enumerations of the set (NodeId → index in g_enumerationTypes).
    private var enumerationTypeIndex: [String: Int] = [:]
    private var enumerationTypes: [NodeSnapshot] = []

    /// Node identifiers keyed by NodeId (deterministic and unique per run).
    private var nodeIdentifiers: [String: String] = [:]
    /// Namespace-scope names handed out this run (node identifiers + derived names).
    private var usedGlobalNames: Set<String> = []
    private var nextSuffix: [String: Int] = [:]
    private var namespaceName = "OpcUa"
    private var baseName = "InformationModel"

    /// Single ISO8601 formatter reused across the whole generation pass,
    /// instead of allocating a fresh one per file/header.
    private let dateFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private lazy var generationTimestamp: String = dateFormatter.string(from: Date())

    init(configuration: CppCodeGeneratorConfiguration = .default) {
        self.configuration = configuration
    }

    // Public Generation Methods

    /// Generate from the current state of an EditableNodeSet (main actor).
    @MainActor
    func generate(from nodeSet: EditableNodeSet) -> CppCodeGeneratorResult {
        generate(from: nodeSet.snapshot())
    }

    /// Generate on the concurrent executor from a snapshot.
    @concurrent
    static func generateInBackground(_ snapshot: NodeSetSnapshot,
                                     configuration: CppCodeGeneratorConfiguration = .default) async throws -> CppCodeGeneratorResult {
        try Task.checkCancellation()
        let result = CppCodeGenerator(configuration: configuration).generate(from: snapshot)
        try Task.checkCancellation()
        return result
    }

    func generate(from snapshot: NodeSetSnapshot) -> CppCodeGeneratorResult {
        prepare(snapshot)

        let headerContent = generateHeader()
        let sourceContent = generateSource(from: snapshot)

        let headerFile = CppCodeGeneratorResult.GeneratedFile(
            filename: "\(baseName).hpp",
            content: headerContent
        )

        let sourceFile = CppCodeGeneratorResult.GeneratedFile(
            filename: "\(baseName).cpp",
            content: sourceContent
        )

        var cmakeFile: CppCodeGeneratorResult.GeneratedFile?
        if configuration.generateCMakeLists {
            cmakeFile = CppCodeGeneratorResult.GeneratedFile(
                filename: "CMakeLists.txt",
                content: generateCMakeLists(),
                isUserOwned: true
            )
        }

        var additionalFiles: [CppCodeGeneratorResult.GeneratedFile] = []

        // Generate type definitions header if needed
        if configuration.generateTypeDefinitions {
            additionalFiles.append(CppCodeGeneratorResult.GeneratedFile(
                filename: "\(baseName)_types.hpp",
                content: generateTypesHeader()
            ))
        }

        if configuration.generateMethodCallbacks {
            additionalFiles.append(CppCodeGeneratorResult.GeneratedFile(
                filename: "\(baseName)_methods.cpp",
                content: generateMethodImplementations(),
                isUserOwned: true
            ))
        }

        // Always emit a runnable main.cpp scaffolding so the bundle is a
        // complete open62541 server out of the box.
        additionalFiles.append(CppCodeGeneratorResult.GeneratedFile(
            filename: "main.cpp",
            content: generateMainCpp(snapshot),
            isUserOwned: true
        ))

        let stats = calculateStatistics(snapshot, headerContent: headerContent, sourceContent: sourceContent)

        var result = CppCodeGeneratorResult(
            headerFile: headerFile,
            sourceFile: sourceFile,
            cmakeFile: cmakeFile,
            additionalFiles: additionalFiles,
            statistics: stats
        )
        result.warnings = warnings
        result.methodCallbackNames = configuration.generateMethodCallbacks
            ? nodes.filter { $0.nodeClass == .method }.map { callbackFunctionName(ident($0)) } : []
        return result
    }

    // Preparation

    private func prepare(_ snapshot: NodeSetSnapshot) {
        indent = 0
        warnings = []
        aliases = snapshot.aliasMap
        namespaceName = identifierBase(configuration.namespaceName, digitPrefix: "N_")
        if namespaceName.isEmpty { namespaceName = "OpcUa" }
        baseName = modelIdentifier(snapshot.name)
        namespaceTable = snapshot.namespaceTable
        namespaceCount = max((namespaceTable.map(\.index).max() ?? 0) + 1, 1)

        var seen = Set<String>()
        let unique = snapshot.nodes.filter { seen.insert($0.nodeId).inserted }
        skippedDuplicateCount = snapshot.nodes.count - unique.count
        if skippedDuplicateCount > 0 {
            warnings.append(String(localized: "\(skippedDuplicateCount) node(s) with a duplicate NodeId were skipped."))
        }
        nodeIndex = Dictionary(unique.map { ($0.nodeId, $0) }, uniquingKeysWith: { first, _ in first })
        derived = NodeSetDerivedChildren(nodes: unique, nodesById: nodeIndex)
        // EnumStrings is positional: an imported EnumStrings child of an enum whose
        // values are not 0…n-1 is replaced by EnumValues (as in the XML export).
        var suppressed = Set<String>()
        for node in unique where node.nodeClass == .dataType && !node.isOptionSet && !node.enumValues.isEmpty {
            guard let child = derived.child(.enumStrings, of: node.nodeId),
                  !NodeSetBuiltinTypeResolver.isContiguousFromZero(node.enumValues) else { continue }
            suppressed.insert(child)
            warnings.append(String(localized: "The values of enumeration \(node.nodeId) are not 0, 1, 2, …; its EnumStrings property is replaced by EnumValues."))
        }
        nodes = unique.filter { !isMethodArgumentProperty($0) && !suppressed.contains($0.nodeId) }
        emittedIds = Set(nodes.map(\.nodeId))
        enumerationTypes = configuration.generateNodeCreation
            ? nodes.filter { $0.nodeClass == .dataType && !$0.enumValues.isEmpty && !$0.isOptionSet } : []
        enumerationTypeIndex = Dictionary(enumerationTypes.enumerated().map { ($0.element.nodeId, $0.offset) },
                                          uniquingKeysWith: { first, _ in first })
        localDataTypeIds = [:]
        for node in unique where node.nodeClass == .dataType {
            let local = NodeSetXML.localBrowseName(node.browseName)
            if localDataTypeIds[local] == nil { localDataTypeIds[local] = node.nodeId }
        }

        placer = NodeSetPlacement(nodes: nodes, nodesById: nodeIndex, aliases: aliases)
        childrenByParent = [:]
        typeDescendantsCache = [:]
        // Instance hierarchy only: HasSubtype would make every type of the model a
        // "descendant" of i=58/i=63 and pull unrelated declarations into instances.
        for node in nodes where !Self.isTypeClass(node.nodeClass) {
            if let parentId = placementParentId(for: node) {
                childrenByParent[parentId, default: []].append(node.nodeId)
            }
        }
        assignIdentifiers()
    }

    /// InputArguments/OutputArguments variables of a method: created in the
    /// method's finish step from its argument list.
    private func isMethodArgumentProperty(_ node: NodeSnapshot) -> Bool {
        guard node.nodeClass == .variable,
              let info = derived.ownerByChild[node.id] else { return false }
        return info.kind == .inputArguments || info.kind == .outputArguments
    }

    // Identifiers

    private var nodeDigitPrefix: String { configuration.wrapInNamespace ? "_" : "N_" }
    private var createAllFunctionName: String { "create\(baseName)Nodes" }

    private func assignIdentifiers() {
        nodeIdentifiers = [:]
        nextSuffix = [:]
        usedGlobalNames = Self.reservedNames
        usedGlobalNames.formUnion([namespaceName, createAllFunctionName, "NodeClass"])

        for node in nodes {
            var base = identifierBase(qualifiedName(node.browseName).name, digitPrefix: nodeDigitPrefix)
            if base.isEmpty { base = identifierBase(node.displayName, digitPrefix: nodeDigitPrefix) }
            if base.isEmpty { base = "Node" }

            var attempt = nextSuffix[base] ?? 1
            while true {
                let candidate = attempt == 1 ? base : Self.appendSuffix(base, attempt)
                let names = derivedNames(candidate, nodeClass: node.nodeClass)
                if !names.contains(where: usedGlobalNames.contains) {
                    usedGlobalNames.formUnion(names)
                    nodeIdentifiers[node.nodeId] = candidate
                    nextSuffix[base] = attempt + 1
                    break
                }
                attempt += 1
            }
        }
    }

    /// Every namespace-scope name a node contributes; all must be free.
    private func derivedNames(_ identifier: String, nodeClass: EditableNodeClass) -> [String] {
        var names = [constantName(identifier), creationFunctionName(identifier), finishFunctionName(identifier)]
        switch nodeClass {
        case .objectType: names += [identifier, identifier + "Data"]
        case .variableType: names.append(identifier + "Data")
        case .dataType: names.append(identifier)
        case .method: names += [identifier + "Callback", callbackFunctionName(identifier)]
        default: break
        }
        return names
    }

    private func ident(_ node: NodeSnapshot) -> String {
        nodeIdentifiers[node.nodeId] ?? "Node"
    }

    private func constantName(_ identifier: String) -> String { Self.join("NodeId_", identifier) }
    private func creationFunctionName(_ identifier: String) -> String { "create" + identifier }
    private func finishFunctionName(_ identifier: String) -> String { "finish" + identifier }
    private func callbackFunctionName(_ identifier: String) -> String {
        Self.lowerFirst(identifier) + "MethodCallback"
    }

    /// Whitelist transform to a C/C++ identifier: [A-Za-z0-9_] only, runs of
    /// other characters collapse to one "_", no leading/trailing/double "_",
    /// leading digit gets `digitPrefix`, keywords and reserved/stack names get
    /// a trailing "_". Returns "" when nothing usable remains.
    private func identifierBase(_ raw: String, digitPrefix: String) -> String {
        let folded = raw.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
        var out = ""
        var pendingSeparator = false
        for scalar in folded.unicodeScalars {
            guard out.utf8.count < Self.maxIdentifierLength else { break }
            if Self.isAsciiAlphanumeric(scalar) {
                if pendingSeparator && !out.isEmpty { out.append("_") }
                pendingSeparator = false
                out.unicodeScalars.append(scalar)
            } else {
                pendingSeparator = true
            }
        }
        guard let first = out.unicodeScalars.first else { return "" }
        if ("0"..."9").contains(first) { out = digitPrefix + out }
        if Self.reservedNames.contains(out) || out.hasPrefix("UA_") || out.hasPrefix("ua_") {
            out += "_"
        }
        return out
    }

    /// lowerCamel identifier for members / local variables.
    private func localIdentifier(_ raw: String, fallback: String) -> String {
        var base = identifierBase(raw, digitPrefix: "_")
        if base.isEmpty { base = fallback }
        let lowered = Self.lowerFirst(base)
        return Self.reservedNames.contains(lowered) ? lowered + "_" : lowered
    }

    /// Model name for files, header guards, CMake targets and the create function.
    private func modelIdentifier(_ raw: String) -> String {
        var name = identifierBase(raw, digitPrefix: "Model_")
        if name.isEmpty { name = "InformationModel" }
        if Self.cmakeReservedTargets.contains(name.lowercased()) { name += "_model" }
        return name
    }

    private static func appendSuffix(_ base: String, _ n: Int) -> String {
        base.hasSuffix("_") ? "\(base)\(n)" : "\(base)_\(n)"
    }

    /// Concatenate without producing a reserved "__".
    private static func join(_ prefix: String, _ identifier: String) -> String {
        if prefix.hasSuffix("_") && identifier.hasPrefix("_") {
            return prefix + identifier.dropFirst()
        }
        return prefix + identifier
    }

    private static func lowerFirst(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.lowercased() + s.dropFirst()
    }

    private static func isAsciiAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
    }

    private static let maxIdentifierLength = 64

    /// C/C++ keywords, alternative tokens, contextual keywords and names the
    /// generated code or its headers use unqualified (libc, <cstdint>, main.cpp).
    private static let reservedNames: Set<String> = [
        "alignas", "alignof", "and", "and_eq", "asm", "auto", "bitand", "bitor", "bool", "break",
        "case", "catch", "char", "char8_t", "char16_t", "char32_t", "class", "compl", "concept",
        "const", "consteval", "constexpr", "constinit", "const_cast", "continue", "co_await",
        "co_return", "co_yield", "decltype", "default", "delete", "do", "double", "dynamic_cast",
        "else", "enum", "explicit", "export", "extern", "false", "float", "for", "friend", "goto",
        "if", "inline", "int", "long", "mutable", "namespace", "new", "noexcept", "not", "not_eq",
        "nullptr", "operator", "or", "or_eq", "private", "protected", "public", "register",
        "reinterpret_cast", "requires", "return", "short", "signed", "sizeof", "static",
        "static_assert", "static_cast", "struct", "switch", "template", "this", "thread_local",
        "throw", "true", "try", "typedef", "typeid", "typename", "union", "unsigned", "using",
        "virtual", "void", "volatile", "wchar_t", "while", "xor", "xor_eq",
        "restrict", "final", "override", "import", "module", "reflexpr", "synchronized",
        "transaction_safe", "transaction_safe_dynamic", "atomic_cancel", "atomic_commit", "atomic_noexcept",
        // Macros / libc / <cstdint> names used unqualified
        "NULL", "EOF", "errno", "assert", "offsetof", "stdin", "stdout", "stderr", "TRUE", "FALSE",
        "min", "max", "main", "malloc", "calloc", "realloc", "free", "memcpy", "memset", "memcmp",
        "strlen", "signal", "exit", "abort", "printf", "size_t", "ptrdiff_t", "intptr_t", "uintptr_t",
        "int8_t", "int16_t", "int32_t", "int64_t", "uint8_t", "uint16_t", "uint32_t", "uint64_t",
        "INT32_MAX", "INT32_MIN", "INT64_MAX", "INT64_MIN", "SIZE_MAX", "INFINITY", "NAN",
        "SIGINT", "SIGTERM", "EXIT_SUCCESS", "EXIT_FAILURE", "std", "g_running", "stopHandler",
        "NodeCreator", "NodeClass", "nsIndex", "g_namespaceIndex", "g_enumerationTypes",
        "g_enumerationTypeArray", "addReferenceChecked",
        "addModelReferences", "reportFailure"
    ]

    private static let cmakeReservedTargets: Set<String> = [
        "all", "all_build", "clean", "depend", "edit_cache", "help", "install", "install_local",
        "install_strip", "list_install_components", "package", "package_source", "rebuild_cache",
        "run_tests", "test", "zero_check", "preinstall", "experimental", "nightly", "continuous"
    ]

    /// Per-scope unique names (class members, callback locals, enumerators).
    private struct IdentifierScope {
        private var used: Set<String>

        init(reserved: Set<String> = []) { used = reserved }

        mutating func claim(_ base: String) -> String {
            var candidate = base
            var n = 2
            while used.contains(candidate) {
                candidate = CppCodeGenerator.appendSuffix(base, n)
                n += 1
            }
            used.insert(candidate)
            return candidate
        }
    }

    private static let callbackParameterNames: Set<String> = [
        "server", "sessionId", "sessionContext", "methodId", "methodContext", "objectId",
        "objectContext", "inputSize", "input", "outputSize", "output", "rc"
    ]

    // Header Generation

    private func generateHeader() -> String {
        var code = ""

        code += generateFileHeader(filename: "\(baseName).hpp", description: "Generated OPC UA Information Model")

        let guardName = "\(baseName.uppercased())_HPP"
        if configuration.includeHeaderGuards {
            code += "#ifndef \(guardName)\n"
            code += "#define \(guardName)\n\n"
        } else {
            code += "#pragma once\n\n"
        }

        code += generateIncludes()

        if configuration.wrapInNamespace {
            code += "namespace \(namespaceName) {\n\n"
        }

        let objectTypes = orderedObjectTypes()
        if !objectTypes.isEmpty {
            code += "// Forward declarations\n"
            for node in objectTypes {
                code += "class \(ident(node));\n"
            }
            code += "\n"
        }

        code += generateNodeIdConstants()
        code += generateTypeDefinitions()
        code += generateClassDeclarations(objectTypes)

        if configuration.generateMethodCallbacks {
            code += generateMethodCallbackTypes()
        }

        if configuration.generateNodeCreation {
            code += generateNodeCreationDeclarations()
        }

        if configuration.wrapInNamespace {
            code += "} // namespace \(namespaceName)\n\n"
        }

        if configuration.includeHeaderGuards {
            code += "#endif // \(guardName)\n"
        }

        return code
    }

    // Source Generation

    private func generateSource(from snapshot: NodeSetSnapshot) -> String {
        var code = ""

        code += generateFileHeader(filename: "\(baseName).cpp", description: "Generated OPC UA Information Model Implementation")

        code += "#include \"\(baseName).hpp\"\n"
        if configuration.generateTypeDefinitions {
            code += "#include \"\(baseName)_types.hpp\"\n"
        }
        code += "\n"
        code += "#include <open62541/server.h>\n"
        code += "#include <open62541/plugin/log_stdout.h>\n"
        code += "\n"

        if configuration.wrapInNamespace {
            code += "namespace \(namespaceName) {\n\n"
        }

        code += generateNamespaceMapping()
        code += generateNodeIdDefinitions()
        code += generateEnumerationTypeArray()

        if configuration.generateNodeCreation {
            code += generateNodeCreationImplementations(from: snapshot)
        }

        if configuration.wrapInNamespace {
            code += "} // namespace \(namespaceName)\n"
        }

        return code
    }

    /// Server namespace index per namespace index of the NodeSet file. The
    /// model URIs are registered in createAll; the server assigns the indices
    /// (ns=1 of a server is its own application namespace).
    private func generateNamespaceMapping() -> String {
        let initial = (0..<namespaceCount).map(String.init).joined(separator: ", ")
        var code = "// Namespace index mapping (NodeSet file index -> server index), filled by\n"
        code += "// \(createAllFunctionName). Until then the file indices are used.\n"
        code += "static UA_UInt16 g_namespaceIndex[\(namespaceCount)] = {\(initial)};\n\n"
        code += "static UA_UInt16 nsIndex(UA_UInt16 fileIndex) {\n"
        code += "    return fileIndex < \(namespaceCount) ? g_namespaceIndex[fileIndex] : fileIndex;\n"
        code += "}\n\n"
        return code
    }

    /// The model's enumerations as UA_DataTypes (Int32 layout). open62541
    /// accepts values of a DataType only with a matching UA_DataType, which
    /// the nodeset compiler would generate; enumerations need nothing more.
    private func generateEnumerationTypeArray() -> String {
        guard !enumerationTypes.isEmpty else { return "" }
        var code = "// Enumerations of the model, registered in UA_ServerConfig::customDataTypes by\n"
        code += "// \(createAllFunctionName) so the server accepts their values.\n"
        code += "static UA_DataType g_enumerationTypes[\(enumerationTypes.count)];\n"
        code += "static UA_DataTypeArray g_enumerationTypeArray = {nullptr, \(enumerationTypes.count), g_enumerationTypes, false};\n\n"
        return code
    }

    private func generateEnumerationTypeRegistration() -> String {
        guard !enumerationTypes.isEmpty else { return "" }
        var code = "    // Enumeration DataTypes (after the namespaces: their NodeIds use them).\n"
        for (index, node) in enumerationTypes.enumerated() {
            code += "    g_enumerationTypes[\(index)] = UA_TYPES[UA_TYPES_INT32];\n"
            code += "    g_enumerationTypes[\(index)].typeId = \(nodeIdExpression(node.nodeId));\n"
            code += "    g_enumerationTypes[\(index)].binaryEncodingId = UA_NODEID_NULL;\n"
            code += "    g_enumerationTypes[\(index)].typeKind = UA_DATATYPEKIND_ENUM;\n"
            code += "#ifdef UA_ENABLE_TYPEDESCRIPTION\n"
            code += "    g_enumerationTypes[\(index)].typeName = \"\(escapeString(qualifiedName(node.browseName).name))\";\n"
            code += "#endif\n"
        }
        code += "    {\n"
        code += "        UA_ServerConfig* config = UA_Server_getConfig(server);\n"
        code += "        if (config->customDataTypes != &g_enumerationTypeArray) {\n"
        code += "            g_enumerationTypeArray.next = config->customDataTypes;\n"
        code += "            config->customDataTypes = &g_enumerationTypeArray;\n"
        code += "        }\n"
        code += "    }\n\n"
        return code
    }

    // Types Header Generation

    private func generateTypesHeader() -> String {
        var code = ""

        code += generateFileHeader(filename: "\(baseName)_types.hpp", description: "Generated OPC UA Type Definitions")

        let guardName = "\(baseName.uppercased())_TYPES_HPP"
        code += "#ifndef \(guardName)\n"
        code += "#define \(guardName)\n\n"

        code += "#include <cstdint>\n"
        code += "#include <functional>\n"
        code += "#include <string>\n"
        code += "#include <vector>\n\n"
        code += "#include <open62541/types.h>\n\n"

        if configuration.wrapInNamespace {
            code += "namespace \(namespaceName) {\n\n"
        }

        for node in nodes where node.nodeClass == .dataType && !node.isAbstract {
            if !node.enumValues.isEmpty && !node.isOptionSet {
                code += generateEnumType(from: node)
            } else if !node.enumValues.isEmpty {
                code += generateOptionSetType(from: node)
            } else if !node.structureFields.isEmpty {
                code += generateDataTypeStruct(from: node)
            }
        }

        for node in nodes where node.nodeClass == .objectType || node.nodeClass == .variableType {
            code += generateStructType(from: node)
        }

        if configuration.wrapInNamespace {
            code += "} // namespace \(namespaceName)\n\n"
        }

        code += "#endif // \(guardName)\n"

        return code
    }

    // Method Implementations Generation

    private func generateMethodImplementations() -> String {
        var code = ""

        code += generateFileHeader(filename: "\(baseName)_methods.cpp",
                                   description: "Method Implementations - edit this file",
                                   userOwned: true)

        code += "#include \"\(baseName).hpp\"\n\n"
        code += "#include <open62541/server.h>\n\n"

        if configuration.wrapInNamespace {
            code += "namespace \(namespaceName) {\n\n"
        }

        for method in nodes where method.nodeClass == .method {
            code += generateMethodCallback(from: method)
        }

        if configuration.wrapInNamespace {
            code += "} // namespace \(namespaceName)\n"
        }

        return code
    }

    // CMakeLists Generation

    private func generateCMakeLists() -> String {
        var cmake = """
        # CMakeLists.txt for \(baseName)
        # Created by iOPCPlayer; safe to edit. A re-export into the same folder updates
        # this file while it is unedited, otherwise it keeps it and writes the new
        # version next to it as CMakeLists.txt.generated.

        cmake_minimum_required(VERSION 3.16)
        project(\(baseName) VERSION 1.0.0 LANGUAGES CXX)

        # C++ Standard
        set(CMAKE_CXX_STANDARD \(configuration.cppStandard == .cpp23 ? "23" : configuration.cppStandard == .cpp20 ? "20" : configuration.cppStandard == .cpp17 ? "17" : "14"))
        set(CMAKE_CXX_STANDARD_REQUIRED ON)
        set(CMAKE_CXX_EXTENSIONS OFF)

        # Find open62541
        find_package(open62541 REQUIRED)

        # Source files
        set(SOURCES
            \(baseName).cpp

        """

        if configuration.generateMethodCallbacks {
            cmake += "    \(baseName)_methods.cpp\n"
        }

        cmake += """
        )

        # Header files
        set(HEADERS
            \(baseName).hpp

        """

        if configuration.generateTypeDefinitions {
            cmake += "    \(baseName)_types.hpp\n"
        }

        cmake += """
        )

        # Create library
        add_library(\(baseName) STATIC ${SOURCES} ${HEADERS})

        target_include_directories(\(baseName)
            PUBLIC
                $<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}>
                $<INSTALL_INTERFACE:include>
        )

        target_link_libraries(\(baseName)
            PUBLIC
                open62541::open62541
        )

        # Compiler warnings
        if(MSVC)
            target_compile_options(\(baseName) PRIVATE /W4)
        else()
            target_compile_options(\(baseName) PRIVATE -Wall -Wextra -Wpedantic)
        endif()

        # Example server executable
        add_executable(\(baseName)_server main.cpp)
        target_link_libraries(\(baseName)_server PRIVATE \(baseName))

        # Installation
        install(TARGETS \(baseName)
            ARCHIVE DESTINATION lib
            LIBRARY DESTINATION lib
            RUNTIME DESTINATION bin
        )

        install(FILES ${HEADERS} DESTINATION include/\(baseName))
        """

        return cmake
    }

    // Helper Generation Methods

    private func generateFileHeader(filename: String, description: String, userOwned: Bool = false) -> String {
        // User-owned files carry no date: an unchanged model must produce
        // identical content, so a re-export recognizes the file as untouched.
        let ownership = userOwned
            ? "Created by iOPCPlayer; safe to edit. A re-export into the same folder updates\n// this file while it is unedited, otherwise it keeps it and writes the new\n// version next to it as \(filename).generated."
            : "AUTO-GENERATED FILE - DO NOT EDIT DIRECTLY (re-export overwrites it)"
        let dateLine = userOwned ? "" : "\n// Date: \(generationTimestamp)"
        return """
        //
        // \(filename)
        // \(description)
        //
        // \(ownership)
        // Generated by iOPCPlayer C++ Code Generator\(dateLine)
        //
        // This code is designed for use with \(CppCodeGeneratorConfiguration.targetDescription)
        // C++ Standard: \(configuration.cppStandard.rawValue)
        //


        """
    }

    private func generateIncludes() -> String {
        var code = "// Standard library includes\n"
        code += "#include <cstdint>\n"
        code += "#include <string>\n"
        code += "#include <vector>\n"
        code += "#include <functional>\n"

        if configuration.cppStandard != .cpp14 {
            code += "#include <optional>\n"
            code += "#include <string_view>\n"
        }

        if configuration.cppStandard == .cpp20 || configuration.cppStandard == .cpp23 {
            code += "#include <span>\n"
            code += "#include <concepts>\n"
        }

        code += "\n// OPC UA stack includes\n"
        code += "#include <open62541/types.h>\n"
        code += "#include <open62541/server.h>\n"

        code += "\n"
        return code
    }

    private func generateNodeIdConstants() -> String {
        var code = "// NodeIds. Accessors, because the server assigns the namespace indices\n"
        code += "// when \(createAllFunctionName) registers the model URIs.\n"

        for node in nodes {
            let constName = constantName(ident(node))

            if configuration.includeDocumentation && !node.nodeDescription.isEmpty {
                code += "/// \\brief \(escapeComment(node.nodeDescription))\n"
            }
            code += "UA_NodeId \(constName)();\n"
        }

        code += "\n"
        return code
    }

    private func generateNodeIdDefinitions() -> String {
        var code = "// NodeId Accessors\n"
        for node in nodes {
            code += "UA_NodeId \(constantName(ident(node)))() {\n"
            code += "    return \(nodeIdExpression(node.nodeId));\n"
            code += "}\n"
        }
        code += "\n"
        return code
    }

    private func generateTypeDefinitions() -> String {
        var code = "// Type Definitions\n\n"

        code += """
        enum class NodeClass : uint8_t {
            Object = 1,
            Variable = 2,
            Method = 4,
            ObjectType = 8,
            VariableType = 16,
            ReferenceType = 32,
            DataType = 64,
            View = 128
        };


        """

        return code
    }

    /// ObjectTypes with supertypes first, so a derived class never names an
    /// incomplete base class.
    private func orderedObjectTypes() -> [NodeSnapshot] {
        topologicalOrder(nodes.filter { $0.nodeClass == .objectType }) { node in
            supertypeId(of: node).map { [$0] } ?? []
        }
    }

    private func generateClassDeclarations(_ objectTypes: [NodeSnapshot]) -> String {
        var code = "// ObjectType Class Declarations\n\n"
        var declared = Set<String>()
        for node in objectTypes {
            code += generateClassDeclaration(from: node, declared: declared)
            declared.insert(node.nodeId)
        }
        return code
    }

    private func generateClassDeclaration(from node: NodeSnapshot, declared: Set<String>) -> String {
        var code = ""
        let className = ident(node)

        if configuration.includeDocumentation {
            code += "/**\n"
            code += " * @class \(className)\n"
            code += " * @brief \(escapeComment(node.displayName))\n"
            if !node.nodeDescription.isEmpty {
                code += " * \(escapeComment(node.nodeDescription))\n"
            }
            code += " */\n"
        }

        code += "class \(className)"
        // Base class only when the supertype is modeled here and already complete.
        if let superId = supertypeId(of: node), superId != node.nodeId, declared.contains(superId),
           let parentIdentifier = nodeIdentifiers[superId] {
            code += " : public \(parentIdentifier)"
        }
        code += " {\n"
        code += "public:\n"
        code += "    \(className)() = default;\n"
        code += "    virtual ~\(className)() = default;\n\n"

        var scope = IdentifierScope(reserved: [className])
        for ref in node.references where ref.isForward {
            let refId = referenceNumericId(ref.referenceType)
            guard refId == 47 || refId == 46, let child = nodeIndex[ref.targetNodeId] else { continue }
            let member = scope.claim(Self.join("m_", localIdentifier(qualifiedName(child.browseName).name, fallback: "member")))
            code += "    \(cppMemberType(for: child)) \(member);\n"
        }

        code += "};\n\n"
        return code
    }

    private func generateMethodCallbackTypes() -> String {
        var code = "// Method Callbacks\n\n"

        for method in nodes where method.nodeClass == .method {
            let identifier = ident(method)
            code += "/**\n"
            code += " * @brief Callback for the \(escapeComment(method.displayName)) method (see \(baseName)_methods.cpp)\n"
            code += " */\n"
            code += "using \(identifier)Callback = UA_MethodCallback;\n"
            code += "UA_StatusCode \(callbackFunctionName(identifier))(\n"
            code += callbackParameterList()
            code += ");\n\n"
        }

        return code
    }

    private func callbackParameterList() -> String {
        """
            UA_Server* server,
            const UA_NodeId* sessionId,
            void* sessionContext,
            const UA_NodeId* methodId,
            void* methodContext,
            const UA_NodeId* objectId,
            void* objectContext,
            size_t inputSize,
            const UA_Variant* input,
            size_t outputSize,
            UA_Variant* output

        """
    }

    private func generateNodeCreationDeclarations() -> String {
        var code = "// Node Creation\n\n"

        code += "/**\n"
        code += " * @brief Registers the model namespaces and creates all nodes of the \(baseName) information model.\n"
        code += " * A failing node or reference is logged and skipped; the rest is still created.\n"
        code += " * Call it once per server (the namespace index mapping is process-wide).\n"
        code += " * @param server The OPC UA server instance\n"
        code += " * @return UA_STATUSCODE_GOOD, or the first error encountered\n"
        code += " */\n"
        code += "UA_StatusCode \(createAllFunctionName)(UA_Server* server);\n\n"
        return code
    }

    // Node creation (two-phase, like the open62541 nodeset compiler)

    private func generateNodeCreationImplementations(from snapshot: NodeSetSnapshot) -> String {
        var code = "// Node Creation Implementations\n\n"

        let orderedNodes = orderNodesForCreation(nodes)
        let references = orderedNodes.isEmpty ? [] : modelReferences()

        for node in nodes {
            // Cooperative cancellation; generateInBackground then throws.
            if Task.isCancelled { break }
            code += generateSingleNodeCreation(node)
        }
        if !references.isEmpty {
            code += generateReferencePhase(references)
        }

        code += "UA_StatusCode \(createAllFunctionName)(UA_Server* server) {\n"
        code += generateNamespaceRegistration(snapshot)
        code += generateEnumerationTypeRegistration()

        if skippedDuplicateCount > 0 {
            code += "    // NOTE: \(skippedDuplicateCount) node(s) with a duplicate NodeId were skipped.\n\n"
        }

        if orderedNodes.isEmpty {
            code += "    return UA_STATUSCODE_GOOD;\n"
            code += "}\n\n"
            return code
        }

        // Parents before children, types before instances. A failing node is
        // logged and skipped so one bad node does not abort the whole start.
        code += "    struct NodeCreator {\n"
        code += "        const char* nodeId;\n"
        code += "        UA_StatusCode (*begin)(UA_Server*);\n"
        code += "        UA_StatusCode (*finish)(UA_Server*);\n"
        code += "        bool finishFirst;  // ReferenceTypes: later nodes need their subtype information\n"
        code += "    };\n"
        code += "    static const NodeCreator creators[] = {\n"
        for node in orderedNodes {
            let id = ident(node)
            code += "        {\"\(escapeString(node.nodeId))\", &\(creationFunctionName(id)), &\(finishFunctionName(id)), \(node.nodeClass == .referenceType)},\n"
        }
        code += "    };\n"
        code += "    const size_t count = sizeof(creators) / sizeof(creators[0]);\n"
        code += "    bool begun[sizeof(creators) / sizeof(creators[0])] = {};\n\n"
        code += "    UA_StatusCode firstError = UA_STATUSCODE_GOOD;\n"
        code += "    size_t failed = 0;\n\n"
        code += "    // Phase 1: add every node; ReferenceTypes are finished right away.\n"
        code += "    for (size_t i = 0; i < count; ++i) {\n"
        code += "        UA_StatusCode rc = creators[i].begin(server);\n"
        code += "        if (rc == UA_STATUSCODE_GOOD && creators[i].finishFirst) {\n"
        code += "            rc = creators[i].finish(server);\n"
        code += "        }\n"
        code += "        begun[i] = (rc == UA_STATUSCODE_GOOD);\n"
        code += "        if (rc != UA_STATUSCODE_GOOD) {\n"
        code += "            reportFailure(\"Creating node\", creators[i].nodeId, rc, &failed, &firstError);\n"
        code += "        }\n"
        code += "    }\n\n"
        if !references.isEmpty {
            code += "    // Phase 2: modelling rules, further parents and non-hierarchical references.\n"
            code += "    addModelReferences(server, &failed, &firstError);\n\n"
        }
        code += "    // Phase 3: finish the nodes, children before parents, so open62541 finds\n"
        code += "    // the modeled children instead of adding duplicate mandatory ones.\n"
        code += "    for (size_t i = count; i-- > 0;) {\n"
        code += "        if (!begun[i] || creators[i].finishFirst) {\n"
        code += "            continue;\n"
        code += "        }\n"
        code += "        const UA_StatusCode rc = creators[i].finish(server);\n"
        code += "        if (rc != UA_STATUSCODE_GOOD) {\n"
        code += "            reportFailure(\"Finishing node\", creators[i].nodeId, rc, &failed, &firstError);\n"
        code += "        }\n"
        code += "    }\n\n"
        code += "    if (failed > 0) {\n"
        code += "        UA_LOG_WARNING(UA_Log_Stdout, UA_LOGCATEGORY_USERLAND,\n"
        code += "                       \"%lu node or reference operations of %lu nodes failed\",\n"
        code += "                       static_cast<unsigned long>(failed),\n"
        code += "                       static_cast<unsigned long>(count));\n"
        code += "    }\n"
        code += "    return firstError;\n"
        code += "}\n\n"

        return Self.reportFailureFunction + code
    }

    private static let reportFailureFunction = """
    static void reportFailure(const char* what, const char* subject, UA_StatusCode rc,
                              size_t* failed, UA_StatusCode* firstError) {
        UA_LOG_WARNING(UA_Log_Stdout, UA_LOGCATEGORY_USERLAND,
                       "%s %s failed: %s", what, subject, UA_StatusCode_name(rc));
        if (*firstError == UA_STATUSCODE_GOOD) {
            *firstError = rc;
        }
        ++*failed;
    }


    """

    /// Registers every model namespace (index >= 1 of the file) and records the
    /// index the server assigns. Namespaces without nodes here belong to
    /// required models whose NodeSets must be loaded into the server first.
    private func generateNamespaceRegistration(_ snapshot: NodeSetSnapshot) -> String {
        let entries = namespaceTable.filter { $0.index >= 1 }
        guard !entries.isEmpty else { return "    (void)server;\n" }
        let localNamespaces = Set(nodes.compactMap { NodeSetStandardIds.namespaceIndex(ofNodeId: $0.nodeId) })
        var code = "    // Register the model namespaces (UA Part 5); the server assigns the indices.\n"
        for ns in entries {
            if !localNamespaces.contains(ns.index) && ns.index != snapshot.modelNamespaceIndex {
                code += "    // Requires the model \(escapeComment(ns.uri)): load its NodeSet into the server\n"
                code += "    // before this call (e.g. with the open62541 nodeset compiler).\n"
                warnings.append(String(localized: "The model uses namespace \(ns.uri) without defining nodes in it. Load that NodeSet into the server before calling \(createAllFunctionName)."))
            }
            code += "    g_namespaceIndex[\(ns.index)] = UA_Server_addNamespace(server, \"\(escapeString(ns.uri))\");\n"
            code += "    if (g_namespaceIndex[\(ns.index)] == 0) {\n"
            code += "        return UA_STATUSCODE_BADOUTOFMEMORY;\n"
            code += "    }\n"
        }
        code += "\n"
        return code
    }

    /// One reference added in phase 2, normalized to the forward direction.
    private struct ModelReference: Hashable {
        let source: String
        let referenceType: String
        let target: String
    }

    /// All references not created by addNode_begin: references from the
    /// NodeSet (forward / inverse deduplicated) plus the modelling rules.
    private func modelReferences() -> [ModelReference] {
        var excluded = Set<ModelReference>()
        for node in nodes {
            if let parentId = placementParentId(for: node), let refType = placementReferenceType(for: node) {
                excluded.insert(ModelReference(source: parentId, referenceType: canonicalReferenceType(refType),
                                               target: node.nodeId))
            }
            if let typeDefinition = typeDefinitionId(of: node), node.nodeClass == .object || node.nodeClass == .variable {
                excluded.insert(ModelReference(source: node.nodeId, referenceType: "i=40", target: typeDefinition))
            }
            if Self.isTypeClass(node.nodeClass), let supertype = supertypeId(of: node) {
                excluded.insert(ModelReference(source: supertype, referenceType: "i=45", target: node.nodeId))
            }
        }

        var seen = Set<ModelReference>()
        var result: [ModelReference] = []
        func add(_ reference: ModelReference) {
            // Nodes of the set that are not emitted (method argument properties)
            // are created by the method itself.
            for end in [reference.source, reference.target] where nodeIndex[end] != nil && !emittedIds.contains(end) {
                return
            }
            guard !excluded.contains(reference), seen.insert(reference).inserted else { return }
            result.append(reference)
        }

        for node in nodes {
            var hasRule = false
            for ref in node.references {
                let type = canonicalReferenceType(ref.referenceType)
                if ref.isForward && type == "i=37" { hasRule = true }
                let target = aliases[ref.targetNodeId] ?? ref.targetNodeId
                add(ref.isForward
                    ? ModelReference(source: node.nodeId, referenceType: type, target: target)
                    : ModelReference(source: target, referenceType: type, target: node.nodeId))
            }
            if let rule = node.modellingRule, !hasRule {
                add(ModelReference(source: node.nodeId, referenceType: "i=37", target: "i=\(rule.nodeIdValue)"))
            }
        }
        return result
    }

    private func generateReferencePhase(_ references: [ModelReference]) -> String {
        var code = """
        static void addReferenceChecked(UA_Server* server, const UA_NodeId source, const UA_NodeId referenceType,
                                        const UA_NodeId target, const char* description,
                                        size_t* failed, UA_StatusCode* firstError) {
            const UA_StatusCode rc = UA_Server_addReference(server, source, referenceType,
                                                            UA_EXPANDEDNODEID_NODEID(target), true);
            if (rc == UA_STATUSCODE_GOOD || rc == UA_STATUSCODE_BADDUPLICATEREFERENCENOTALLOWED) {
                return;
            }
            reportFailure("Adding reference", description, rc, failed, firstError);
        }

        static void addModelReferences(UA_Server* server, size_t* failed, UA_StatusCode* firstError) {

        """
        for reference in references {
            let description = "\(reference.source) \(reference.referenceType) \(reference.target)"
            code += "    addReferenceChecked(server, \(nodeIdExpression(reference.source)), "
                + "\(nodeIdExpression(reference.referenceType)), \(nodeIdExpression(reference.target)),\n"
            code += "                        \"\(escapeString(description))\", failed, firstError);\n"
        }
        code += "}\n\n"
        return code
    }

    /// Reference type as a NodeId string ("i=47", "ns=1;i=4001").
    private func canonicalReferenceType(_ referenceType: String) -> String {
        if let id = referenceNumericId(referenceType) { return "i=\(id)" }
        return NodeSetStandardIds.resolve(referenceType, aliases: aliases)
    }

    private static func isTypeClass(_ nodeClass: EditableNodeClass) -> Bool {
        switch nodeClass {
        case .objectType, .variableType, .dataType, .referenceType: return true
        default: return false
        }
    }

    /// Emit a runnable `main.cpp` that boots a UA_Server, registers the
    /// generated nodes, and runs until SIGINT. Lets the user `cmake`-build
    /// the bundle into a working server without writing glue code.
    private func generateMainCpp(_ snapshot: NodeSetSnapshot) -> String {
        let qualifier = configuration.wrapInNamespace ? namespaceName + "::" : ""
        return """
        //
        // main.cpp — OPC UA server entry point.
        // Created by iOPCPlayer CppCodeGenerator; safe to edit.
        //
        // Customize port, application name and certificates here. A re-export
        // into the same folder updates this file while it is unedited, otherwise
        // it keeps it and writes the new version next to it as main.cpp.generated.
        //

        #include <open62541/server.h>
        #include <open62541/server_config_default.h>
        #include <open62541/plugin/log_stdout.h>
        #include <signal.h>
        #include <stdlib.h>

        #include "\(baseName).hpp"

        static volatile UA_Boolean g_running = true;
        static void stopHandler(int sig) {
            (void)sig;
            UA_LOG_INFO(UA_Log_Stdout, UA_LOGCATEGORY_USERLAND, "Shutting down…");
            g_running = false;
        }

        int main() {
            signal(SIGINT, stopHandler);
            signal(SIGTERM, stopHandler);

            UA_Server* server = UA_Server_new();
            UA_ServerConfig_setDefault(UA_Server_getConfig(server));

            // Register the NodeSet exported from \(escapeComment(snapshot.name)).
            // Nodes that fail are logged and skipped; the server still starts.
            UA_StatusCode rc = \(qualifier)\(createAllFunctionName)(server);
            if (rc != UA_STATUSCODE_GOOD) {
                UA_LOG_WARNING(UA_Log_Stdout, UA_LOGCATEGORY_USERLAND,
                               "Some nodes could not be created (first error: %s)",
                               UA_StatusCode_name(rc));
            }

            UA_LOG_INFO(UA_Log_Stdout, UA_LOGCATEGORY_USERLAND,
                        "OPC UA Server running on opc.tcp://localhost:4840. Press Ctrl-C to exit.");
            UA_StatusCode runRc = UA_Server_run(server, &g_running);
            UA_Server_delete(server);
            return (runRc == UA_STATUSCODE_GOOD) ? EXIT_SUCCESS : EXIT_FAILURE;
        }

        """
    }

    /// `create<X>` adds the node (addNode_begin), `finish<X>` completes it.
    private func generateSingleNodeCreation(_ node: NodeSnapshot) -> String {
        let id = ident(node)
        var code = "static UA_StatusCode \(creationFunctionName(id))(UA_Server* server) {\n"
        code += generateBegin(node)
        code += "}\n\n"
        code += "static UA_StatusCode \(finishFunctionName(id))(UA_Server* server) {\n"
        code += generateFinish(node)
        code += "}\n\n"
        return code
    }

    private func generateBegin(_ node: NodeSnapshot) -> String {
        switch node.nodeClass {
        case .objectType:
            return generateObjectTypeBegin(node)
        case .variableType:
            return generateVariableTypeBegin(node)
        case .object:
            return generateObjectBegin(node)
        case .variable:
            return generateVariableBegin(node)
        case .method:
            return generateMethodBegin(node)
        case .dataType:
            return generateDataTypeBegin(node)
        case .referenceType:
            return generateReferenceTypeBegin(node)
        case .view:
            return generateViewBegin(node)
        }
    }

    private func generateFinish(_ node: NodeSnapshot) -> String {
        switch node.nodeClass {
        case .method:
            return generateMethodFinish(node)
        case .dataType:
            return generateDataTypeFinish(node)
        default:
            return "    return UA_Server_addNode_finish(server, \(nodeIdExpression(node.nodeId)));\n"
        }
    }

    private func localizedTextExpression(_ text: String) -> String {
        "UA_LOCALIZEDTEXT(const_cast<char*>(\"en-US\"), const_cast<char*>(\"\(escapeString(text))\"))"
    }

    private func qualifiedNameExpression(_ browseName: String) -> String {
        let qn = qualifiedName(browseName)
        return "UA_QUALIFIEDNAME(\(namespaceExpression(qn.ns)), const_cast<char*>(\"\(escapeString(qn.name))\"))"
    }

    /// Server namespace index for a file index (literal 0 for the UA namespace).
    private func namespaceExpression(_ fileIndex: UInt16) -> String {
        fileIndex == 0 ? "0" : "nsIndex(\(fileIndex))"
    }

    private func commonAttributeLines(_ node: NodeSnapshot) -> String {
        var code = "    attr.displayName = \(localizedTextExpression(node.displayName));\n"
        if !node.nodeDescription.isEmpty {
            code += "    attr.description = \(localizedTextExpression(node.nodeDescription));\n"
        }
        if node.writeMask != 0 {
            code += "    attr.writeMask = \(node.writeMask)U;\n"
        }
        if node.userWriteMask != 0 {
            code += "    attr.userWriteMask = \(node.userWriteMask)U;\n"
        }
        return code
    }

    /// `return UA_Server_addNode_begin(...)` with the given arguments.
    private func beginCall(_ node: NodeSnapshot, nodeClass: String, parent: String, reference: String,
                           typeDefinition: String, attributesType: String) -> String {
        var code = "    return UA_Server_addNode_begin(\n"
        code += "        server,\n"
        code += "        \(nodeClass),\n"
        code += "        \(nodeIdExpression(node.nodeId)),\n"
        code += "        \(parent),\n"
        code += "        \(reference),\n"
        code += "        \(qualifiedNameExpression(node.browseName)),\n"
        code += "        \(typeDefinition),\n"
        code += "        &attr,\n"
        code += "        &UA_TYPES[\(attributesType)],\n"
        code += "        nullptr,\n"
        code += "        nullptr\n"
        code += "    );\n"
        return code
    }

    private func generateObjectTypeBegin(_ node: NodeSnapshot) -> String {
        var code = "    UA_ObjectTypeAttributes attr = UA_ObjectTypeAttributes_default;\n"
        code += commonAttributeLines(node)
        if node.isAbstract {
            code += "    attr.isAbstract = true;\n"
        }
        code += "\n"
        let parent = supertypeId(of: node).map { nodeIdExpression($0) } ?? "UA_NODEID_NUMERIC(0, UA_NS0ID_BASEOBJECTTYPE)"
        return code + beginCall(node, nodeClass: "UA_NODECLASS_OBJECTTYPE", parent: parent,
                                reference: "UA_NODEID_NUMERIC(0, UA_NS0ID_HASSUBTYPE)",
                                typeDefinition: "UA_NODEID_NULL", attributesType: "UA_TYPES_OBJECTTYPEATTRIBUTES")
    }

    private func generateVariableTypeBegin(_ node: NodeSnapshot) -> String {
        var code = "    UA_VariableTypeAttributes attr = UA_VariableTypeAttributes_default;\n"
        code += commonAttributeLines(node)
        if node.isAbstract {
            code += "    attr.isAbstract = true;\n"
        }
        code += "    attr.valueRank = \(node.valueRank);\n"
        code += arrayDimensionsCode(node)
        if !node.dataType.isEmpty {
            code += "    attr.dataType = \(nodeIdExpression(resolveDataType(node.dataType)));\n"
        }
        code += variableValueCode(node)
        code += "\n"
        let parent = supertypeId(of: node).map { nodeIdExpression($0) } ?? "UA_NODEID_NUMERIC(0, UA_NS0ID_BASEVARIABLETYPE)"
        return code + beginCall(node, nodeClass: "UA_NODECLASS_VARIABLETYPE", parent: parent,
                                reference: "UA_NODEID_NUMERIC(0, UA_NS0ID_HASSUBTYPE)",
                                typeDefinition: "UA_NODEID_NULL", attributesType: "UA_TYPES_VARIABLETYPEATTRIBUTES")
    }

    private func generateObjectBegin(_ node: NodeSnapshot) -> String {
        var code = "    UA_ObjectAttributes attr = UA_ObjectAttributes_default;\n"
        code += commonAttributeLines(node)
        if node.eventNotifier != 0 {
            code += "    attr.eventNotifier = \(node.eventNotifier);\n"
        }
        code += "\n"

        let place = placement(for: node)
        if place.parentId == nil && place.reference == "UA_NODEID_NULL" {
            code += "    // Not part of the hierarchy (e.g. a DataType encoding); attached by references.\n"
        }
        let typeDefinition = typeDefinitionId(of: node).map { nodeIdExpression($0) }
            ?? "UA_NODEID_NUMERIC(0, UA_NS0ID_BASEOBJECTTYPE)"
        return code + beginCall(node, nodeClass: "UA_NODECLASS_OBJECT", parent: place.parent,
                                reference: place.reference, typeDefinition: typeDefinition,
                                attributesType: "UA_TYPES_OBJECTATTRIBUTES")
    }

    private func generateViewBegin(_ node: NodeSnapshot) -> String {
        var code = "    UA_ViewAttributes attr = UA_ViewAttributes_default;\n"
        code += commonAttributeLines(node)
        if node.eventNotifier != 0 {
            code += "    attr.eventNotifier = \(node.eventNotifier);\n"
        }
        code += "\n"
        var place = placement(for: node)
        if place.parentId == nil {
            place.parent = "UA_NODEID_NUMERIC(0, UA_NS0ID_VIEWSFOLDER)"
            place.reference = "UA_NODEID_NUMERIC(0, UA_NS0ID_ORGANIZES)"
        }
        return code + beginCall(node, nodeClass: "UA_NODECLASS_VIEW", parent: place.parent,
                                reference: place.reference, typeDefinition: "UA_NODEID_NULL",
                                attributesType: "UA_TYPES_VIEWATTRIBUTES")
    }

    private func generateVariableBegin(_ node: NodeSnapshot) -> String {
        var code = "    UA_VariableAttributes attr = UA_VariableAttributes_default;\n"
        code += commonAttributeLines(node)
        code += "    attr.accessLevel = \(node.accessLevel);\n"
        code += "    attr.userAccessLevel = \(node.userAccessLevel);\n"
        if node.historizing {
            code += "    attr.historizing = true;\n"
        }
        if node.minimumSamplingInterval != 0, node.minimumSamplingInterval.isFinite {
            code += "    attr.minimumSamplingInterval = \(node.minimumSamplingInterval);\n"
        }
        if let enumCode = derivedEnumValueCode(node) {
            code += enumCode
        } else {
            code += "    attr.valueRank = \(node.valueRank);\n"
            code += arrayDimensionsCode(node)
            if !node.dataType.isEmpty {
                code += "    attr.dataType = \(nodeIdExpression(resolveDataType(node.dataType)));\n"
            }
            code += variableValueCode(node)
        }
        code += "\n"

        let place = placement(for: node)
        // Properties need PropertyType; open62541 rejects other type definitions.
        let isProperty = place.referenceId == 46
        let typeDefinition = typeDefinitionId(of: node).map { nodeIdExpression($0) }
            ?? (isProperty ? "UA_NODEID_NUMERIC(0, UA_NS0ID_PROPERTYTYPE)" : "UA_NODEID_NUMERIC(0, UA_NS0ID_BASEDATAVARIABLETYPE)")
        return code + beginCall(node, nodeClass: "UA_NODECLASS_VARIABLE", parent: place.parent,
                                reference: place.reference, typeDefinition: typeDefinition,
                                attributesType: "UA_TYPES_VARIABLEATTRIBUTES")
    }

    /// ArrayDimensions for ValueRank >= 1: open62541 requires exactly ValueRank
    /// entries (missing or unparsable entries = 0, any length).
    private func arrayDimensionsCode(_ node: NodeSnapshot) -> String {
        guard node.valueRank >= 1 else { return "" }
        guard node.valueRank <= Self.maxArrayDimensions else {
            return "    // ValueRank \(node.valueRank) exceeds \(Self.maxArrayDimensions) dimensions; ArrayDimensions not set.\n"
        }
        let parsed = node.arrayDimensions.split(separator: ",")
            .map { UInt32($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
        let dimensions = (0..<node.valueRank).map { $0 < parsed.count ? parsed[$0] : 0 }
        var code = "    UA_UInt32 attrArrayDimensions[\(dimensions.count)] = {\(dimensions.map { "\($0)U" }.joined(separator: ", "))};\n"
        code += "    attr.arrayDimensions = attrArrayDimensions;\n"
        code += "    attr.arrayDimensionsSize = \(dimensions.count);\n"
        return code
    }

    private static let maxArrayDimensions = 32

    /// Value of an imported EnumStrings / EnumValues / OptionSetValues property,
    /// rebuilt from its DataType's values (the parser keeps them on the DataType).
    private func derivedEnumValueCode(_ node: NodeSnapshot) -> String? {
        guard let info = derived.ownerByChild[node.id], let owner = nodeIndex[info.ownerId],
              !owner.enumValues.isEmpty else { return nil }
        switch info.kind {
        case .enumStrings where !owner.isOptionSet:
            // Non-contiguous values: the property is not emitted (see prepare).
            guard NodeSetBuiltinTypeResolver.isContiguousFromZero(owner.enumValues) else { return nil }
            return enumValueArrayCode(names: owner.enumValues.map(\.name), entries: nil, target: "attr")
        case .enumValues where !owner.isOptionSet:
            return enumValueArrayCode(names: nil, entries: owner.enumValues, target: "attr")
        case .optionSetValues where owner.isOptionSet:
            return enumValueArrayCode(names: optionSetNames(owner), entries: nil, target: "attr")
        default:
            return nil
        }
    }

    /// One LocalizedText per bit up to the highest used bit (unused bits empty).
    private func optionSetNames(_ node: NodeSnapshot) -> [String] {
        let highest = node.enumValues.map(\.value).filter { $0 >= 0 && $0 < 64 }.max() ?? -1
        var names = Array(repeating: "", count: Int(highest) + 1)
        for entry in node.enumValues where entry.value >= 0 && entry.value <= highest {
            names[Int(entry.value)] = entry.name
        }
        return names
    }

    /// LocalizedText[] (`names`) or EnumValueType[] (`entries`) into `<target>.value`
    /// with matching dataType, valueRank and arrayDimensions.
    private func enumValueArrayCode(names: [String]?, entries: [EnumValueEntry]?, target: String) -> String {
        var code = ""
        let count: Int
        let typeIndex: String
        let arrayName: String
        if let entries {
            count = entries.count
            typeIndex = "UA_TYPES_ENUMVALUETYPE"
            arrayName = "\(target)EnumValues"
            code += "    UA_EnumValueType \(arrayName)[\(count)];\n"
            for (i, entry) in entries.enumerated() {
                code += "    UA_EnumValueType_init(&\(arrayName)[\(i)]);\n"
                code += "    \(arrayName)[\(i)].value = \(Self.int64Literal(entry.value));\n"
                code += "    \(arrayName)[\(i)].displayName = UA_LOCALIZEDTEXT(const_cast<char*>(\"\"), const_cast<char*>(\"\(escapeString(entry.name))\"));\n"
                if !entry.valueDescription.isEmpty {
                    code += "    \(arrayName)[\(i)].description = \(localizedTextExpression(entry.valueDescription));\n"
                }
            }
        } else {
            let texts = names ?? []
            count = texts.count
            typeIndex = "UA_TYPES_LOCALIZEDTEXT"
            arrayName = "\(target)EnumStrings"
            code += "    UA_LocalizedText \(arrayName)[\(max(count, 1))];\n"
            for (i, text) in texts.enumerated() {
                code += "    \(arrayName)[\(i)] = UA_LOCALIZEDTEXT(const_cast<char*>(\"\"), const_cast<char*>(\"\(escapeString(text))\"));\n"
            }
        }
        code += "    \(target).dataType = UA_TYPES[\(typeIndex)].typeId;\n"
        code += "    \(target).valueRank = UA_VALUERANK_ONE_DIMENSION;\n"
        code += "    UA_UInt32 \(target)Dimensions = \(count);\n"
        code += "    \(target).arrayDimensions = &\(target)Dimensions;\n"
        code += "    \(target).arrayDimensionsSize = 1;\n"
        code += "    UA_Variant_setArray(&\(target).value, \(arrayName), \(count), &UA_TYPES[\(typeIndex)]);\n"
        return code
    }

    // Variable values

    private static let builtinCppTypes: [String: (cpp: String, uaType: String)] = [
        "Boolean": ("UA_Boolean", "UA_TYPES_BOOLEAN"),
        "SByte": ("UA_SByte", "UA_TYPES_SBYTE"),
        "Byte": ("UA_Byte", "UA_TYPES_BYTE"),
        "Int16": ("UA_Int16", "UA_TYPES_INT16"),
        "UInt16": ("UA_UInt16", "UA_TYPES_UINT16"),
        "Int32": ("UA_Int32", "UA_TYPES_INT32"),
        "UInt32": ("UA_UInt32", "UA_TYPES_UINT32"),
        "Int64": ("UA_Int64", "UA_TYPES_INT64"),
        "UInt64": ("UA_UInt64", "UA_TYPES_UINT64"),
        "Float": ("UA_Float", "UA_TYPES_FLOAT"),
        "Double": ("UA_Double", "UA_TYPES_DOUBLE"),
        "String": ("UA_String", "UA_TYPES_STRING"),
        "DateTime": ("UA_DateTime", "UA_TYPES_DATETIME"),
        "Guid": ("UA_Guid", "UA_TYPES_GUID"),
        "ByteString": ("UA_ByteString", "UA_TYPES_BYTESTRING"),
        "NodeId": ("UA_NodeId", "UA_TYPES_NODEID"),
        "ExpandedNodeId": ("UA_ExpandedNodeId", "UA_TYPES_EXPANDEDNODEID"),
        "StatusCode": ("UA_StatusCode", "UA_TYPES_STATUSCODE"),
        "QualifiedName": ("UA_QualifiedName", "UA_TYPES_QUALIFIEDNAME"),
        "LocalizedText": ("UA_LocalizedText", "UA_TYPES_LOCALIZEDTEXT"),
        "Range": ("UA_Range", "UA_TYPES_RANGE")
    ]

    private func builtinTypeName(for dataType: String) -> String? {
        NodeSetBuiltinTypeResolver.builtinTypeName(for: dataType, aliases: aliases, nodesById: nodeIndex)
    }

    /// Initial value assignment into `attr.value` (scalar or 1-D array).
    private func variableValueCode(_ node: NodeSnapshot) -> String {
        guard !node.value.isEmpty else { return "" }
        guard let typeName = builtinTypeName(for: node.dataType),
              var info = Self.builtinCppTypes[typeName].map({ (cpp: $0.cpp, type: "&UA_TYPES[\($0.uaType)]") }) else {
            return "    // TODO: Set initial value for data type: \(escapeComment(node.dataType))\n"
        }
        // open62541 type-checks the Variant type against the DataType and
        // rejects a plain Int32 for an enumeration modeled here; its registered
        // UA_DataType (see enumerationTypeCode) carries the right type id.
        if let index = enumerationTypeIndex[resolveDataType(node.dataType)] {
            info.type = "&g_enumerationTypes[\(index)]"
        }

        let allowSemicolon = typeName != "NodeId" && typeName != "ExpandedNodeId"
        let (items, isArray) = NodeSetValueFormat.items(of: node.value, valueRank: node.valueRank,
                                                        isArray: node.valueIsArray, allowSemicolon: allowSemicolon)

        let expressions = items.map { valueExpression(typeName, $0) }
        guard !expressions.isEmpty, !expressions.contains(where: { $0 == nil }) else {
            return "    // TODO: Set initial value for data type: \(escapeComment(node.dataType))\n"
        }
        let values = expressions.compactMap { $0 }

        if isArray {
            var code = "    \(info.cpp) valueArray[\(values.count)] = {\n"
            code += values.map { "        \($0)" }.joined(separator: ",\n")
            code += "\n    };\n"
            code += "    UA_Variant_setArray(&attr.value, valueArray, \(values.count), \(info.type));\n"
            return code
        }
        var code = "    \(info.cpp) value = \(values[0]);\n"
        code += "    UA_Variant_setScalar(&attr.value, &value, \(info.type));\n"
        return code
    }

    /// C++ expression for one element of `typeName`; nil when not representable.
    private func valueExpression(_ typeName: String, _ rawText: String) -> String? {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch typeName {
        case "Boolean":
            let lowered = text.lowercased()
            return lowered == "true" || lowered == "1" ? "true" : "false"
        case "SByte": return cIntegerLiteral(text, as: Int8.self)
        case "Byte": return cIntegerLiteral(text, as: UInt8.self)
        case "Int16": return cIntegerLiteral(text, as: Int16.self)
        case "UInt16": return cIntegerLiteral(text, as: UInt16.self)
        case "Int32": return cIntegerLiteral(text, as: Int32.self)
        case "UInt32": return cIntegerLiteral(text, as: UInt32.self)
        case "Int64": return cIntegerLiteral(text, as: Int64.self)
        case "UInt64": return cIntegerLiteral(text, as: UInt64.self)
        case "Float": return cFloatingLiteral(text, as: Float.self) + "f"
        case "Double": return cFloatingLiteral(text, as: Double.self)
        case "String":
            return "UA_String{\(rawText.utf8.count), (UA_Byte*)\"\(escapeString(rawText))\"}"
        case "LocalizedText":
            return "UA_LOCALIZEDTEXT(const_cast<char*>(\"\"), const_cast<char*>(\"\(escapeString(rawText))\"))"
        case "DateTime":
            return dateTimeLiteral(text)
        case "Guid":
            return Self.parseGuid(text).map(guidLiteral)
        case "ByteString":
            guard let data = Data(base64Encoded: text) else { return nil }
            return "UA_ByteString{\(data.count), (UA_Byte*)\"\(cByteLiteral(Array(data)))\"}"
        case "NodeId":
            return nodeIdExpression(text)
        case "StatusCode":
            let code = text.lowercased().hasPrefix("0x") ? UInt32(text.dropFirst(2), radix: 16) : UInt32(text)
            return code.map { "\($0)U" }
        case "QualifiedName":
            // Value model: "ns:Name", a missing/non-numeric prefix means ns=0.
            var namespaceIndex: UInt16 = 0
            var name = rawText
            if let colon = rawText.firstIndex(of: ":"), let ns = UInt16(rawText[rawText.startIndex..<colon]) {
                namespaceIndex = ns
                name = String(rawText[rawText.index(after: colon)...])
            }
            return "UA_QUALIFIEDNAME(\(namespaceIndex), const_cast<char*>(\"\(escapeString(name))\"))"
        case "Range":
            guard let range = NodeSetValueFormat.parseRange(text),
                  let low = Double(range.low), let high = Double(range.high) else { return nil }
            return "UA_Range{\(low.description), \(high.description)}"
        default:
            return nil
        }
    }

    private func dateTimeLiteral(_ text: String) -> String? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = formatter.date(from: text)
        if date == nil {
            formatter.formatOptions = [.withInternetDateTime]
            date = formatter.date(from: text)
        }
        guard let date else { return nil }
        let ticks = (date.timeIntervalSince1970 * 10_000_000).rounded()
        guard ticks.isFinite, abs(ticks) < 9.0e18 else { return nil }
        return "(UA_DATETIME_UNIX_EPOCH + (\(Int64(ticks))LL))"
    }

    private func generateMethodBegin(_ node: NodeSnapshot) -> String {
        var code = "    UA_MethodAttributes attr = UA_MethodAttributes_default;\n"
        code += commonAttributeLines(node)
        code += "    attr.executable = true;\n"
        code += "    attr.userExecutable = true;\n\n"
        let place = placement(for: node)
        return code + beginCall(node, nodeClass: "UA_NODECLASS_METHOD", parent: place.parent,
                                reference: place.reference, typeDefinition: "UA_NODEID_NULL",
                                attributesType: "UA_TYPES_METHODATTRIBUTES")
    }

    /// Adds the callback and the InputArguments / OutputArguments properties.
    private func generateMethodFinish(_ node: NodeSnapshot) -> String {
        var code = ""
        let callback = configuration.generateMethodCallbacks
            ? "&\(callbackFunctionName(ident(node)))"
            : "nullptr"  // no stub generated: method exists but is not executable

        if !node.inputArguments.isEmpty {
            code += "    UA_Argument inputArgs[\(node.inputArguments.count)];\n"
            for (i, arg) in node.inputArguments.enumerated() {
                code += generateOpen62541Argument(arg, index: i, arrayName: "inputArgs")
            }
            code += "\n"
        }

        if !node.outputArguments.isEmpty {
            code += "    UA_Argument outputArgs[\(node.outputArguments.count)];\n"
            for (i, arg) in node.outputArguments.enumerated() {
                code += generateOpen62541Argument(arg, index: i, arrayName: "outputArgs")
            }
            code += "\n"
        }

        code += modeledArgumentPropertyCode(node, kind: .inputArguments, arrayName: "inputArgs",
                                            count: node.inputArguments.count)
        code += modeledArgumentPropertyCode(node, kind: .outputArguments, arrayName: "outputArgs",
                                            count: node.outputArguments.count)
        code += "    return UA_Server_addMethodNode_finish(\n"
        code += "        server,\n"
        code += "        \(nodeIdExpression(node.nodeId)),\n"
        code += "        \(callback),\n"
        code += "        \(node.inputArguments.count), \(node.inputArguments.isEmpty ? "nullptr" : "inputArgs"),\n"
        code += "        \(node.outputArguments.count), \(node.outputArguments.isEmpty ? "nullptr" : "outputArgs")\n"
        code += "    );\n"
        return code
    }

    /// A modeled InputArguments / OutputArguments property keeps its NodeId:
    /// it is added here (as UA_Server_addMethodNodeEx would with a requested
    /// NodeId), and UA_Server_addMethodNode_finish then finds it by
    /// BrowseName instead of creating one with a random NodeId.
    private func modeledArgumentPropertyCode(_ node: NodeSnapshot, kind: NodeSetDerivedKind,
                                             arrayName: String, count: Int) -> String {
        guard count > 0, let propertyId = derived.child(kind, of: node.nodeId) else { return "" }
        let name = kind.rawValue
        var code = "    {\n"
        code += "        UA_VariableAttributes argAttr = UA_VariableAttributes_default;\n"
        code += "        argAttr.displayName = UA_LOCALIZEDTEXT(const_cast<char*>(\"\"), const_cast<char*>(\"\(name)\"));\n"
        code += "        argAttr.dataType = UA_TYPES[UA_TYPES_ARGUMENT].typeId;\n"
        code += "        argAttr.valueRank = UA_VALUERANK_ONE_DIMENSION;\n"
        code += "        UA_UInt32 argDimension = \(count);\n"
        code += "        argAttr.arrayDimensions = &argDimension;\n"
        code += "        argAttr.arrayDimensionsSize = 1;\n"
        code += "        UA_Variant_setArray(&argAttr.value, \(arrayName), \(count), &UA_TYPES[UA_TYPES_ARGUMENT]);\n"
        code += "        UA_StatusCode argStatus = UA_Server_addVariableNode(\n"
        code += "            server, \(nodeIdExpression(propertyId)), \(nodeIdExpression(node.nodeId)),\n"
        code += "            UA_NODEID_NUMERIC(0, UA_NS0ID_HASPROPERTY), UA_QUALIFIEDNAME(0, const_cast<char*>(\"\(name)\")),\n"
        code += "            UA_NODEID_NUMERIC(0, UA_NS0ID_PROPERTYTYPE), argAttr, nullptr, nullptr);\n"
        code += "        if (argStatus != UA_STATUSCODE_GOOD && argStatus != UA_STATUSCODE_BADNODEIDEXISTS) {\n"
        code += "            return argStatus;\n"
        code += "        }\n"
        code += "    }\n"
        return code
    }

    private func generateOpen62541Argument(_ arg: ArgumentSnapshot, index: Int, arrayName: String) -> String {
        var code = ""
        code += "    UA_Argument_init(&\(arrayName)[\(index)]);\n"
        code += "    \(arrayName)[\(index)].name = UA_STRING(const_cast<char*>(\"\(escapeString(arg.name))\"));\n"
        code += "    \(arrayName)[\(index)].dataType = \(nodeIdExpression(resolveDataType(arg.dataType)));\n"
        code += "    \(arrayName)[\(index)].valueRank = \(arg.valueRank);\n"
        if !arg.description.isEmpty {
            code += "    \(arrayName)[\(index)].description = \(localizedTextExpression(arg.description));\n"
        }
        return code
    }

    private func generateDataTypeBegin(_ node: NodeSnapshot) -> String {
        var code = "    UA_DataTypeAttributes attr = UA_DataTypeAttributes_default;\n"
        code += commonAttributeLines(node)
        if node.isAbstract {
            code += "    attr.isAbstract = true;\n"
        }
        code += "\n"

        // open62541 1.4 has no dataTypeDefinition in UA_DataTypeAttributes; the
        // DataTypeDefinition attribute is served only for UA_DataType entries in
        // UA_ServerConfig::customDataTypes (e.g. from the nodeset compiler).
        if !node.structureFields.isEmpty {
            let fields = node.structureFields.map { escapeComment($0.name) }.joined(separator: ", ")
            code += "    // \(node.isUnion ? "Union" : "Structure") fields: \(fields)\n"
            code += "    // Register a UA_DataType in UA_ServerConfig::customDataTypes to expose the\n"
            code += "    // DataTypeDefinition and to en/decode values of this type.\n"
        }

        let parent = supertypeId(of: node).map { nodeIdExpression($0) } ?? "UA_NODEID_NUMERIC(0, UA_NS0ID_BASEDATATYPE)"
        return code + beginCall(node, nodeClass: "UA_NODECLASS_DATATYPE", parent: parent,
                                reference: "UA_NODEID_NUMERIC(0, UA_NS0ID_HASSUBTYPE)",
                                typeDefinition: "UA_NODEID_NULL", attributesType: "UA_TYPES_DATATYPEATTRIBUTES")
    }

    /// Finishes the DataType and, for enumerations / OptionSets the NodeSet
    /// does not model a property for, adds EnumStrings, EnumValues or OptionSetValues.
    private func generateDataTypeFinish(_ node: NodeSnapshot) -> String {
        var code = "    UA_StatusCode retval = UA_Server_addNode_finish(server, \(nodeIdExpression(node.nodeId)));\n"
        let kinds: [NodeSetDerivedKind] = node.isOptionSet ? [.optionSetValues] : [.enumStrings, .enumValues]
        let modeled = kinds.contains { kind in
            derived.child(kind, of: node.nodeId).map(emittedIds.contains) ?? false
        }
        if !node.enumValues.isEmpty && !modeled {
            code += "    if (retval != UA_STATUSCODE_GOOD) {\n"
            code += "        return retval;\n"
            code += "    }\n\n"
            code += enumPropertyCode(node)
        }
        code += "    return retval;\n"
        return code
    }

    /// EnumStrings (values 0..n-1), EnumValues (other values) or, for an
    /// OptionSet, OptionSetValues property of a DataType.
    private func enumPropertyCode(_ node: NodeSnapshot) -> String {
        let propertyName: String
        let arrayCode: String
        if node.isOptionSet {
            propertyName = "OptionSetValues"
            arrayCode = enumValueArrayCode(names: optionSetNames(node), entries: nil, target: "pattr")
        } else if NodeSetBuiltinTypeResolver.isContiguousFromZero(node.enumValues) {
            propertyName = "EnumStrings"
            arrayCode = enumValueArrayCode(names: node.enumValues.map(\.name), entries: nil, target: "pattr")
        } else {
            propertyName = "EnumValues"
            arrayCode = enumValueArrayCode(names: nil, entries: node.enumValues, target: "pattr")
        }
        var code = "    UA_VariableAttributes pattr = UA_VariableAttributes_default;\n"
        code += "    pattr.displayName = UA_LOCALIZEDTEXT(const_cast<char*>(\"\"), const_cast<char*>(\"\(propertyName)\"));\n"
        code += arrayCode
        code += "    retval = UA_Server_addVariableNode(\n"
        code += "        server,\n"
        code += "        UA_NODEID_NUMERIC(\(namespaceExpression(namespaceIndex(of: node.nodeId))), 0),\n"
        code += "        \(nodeIdExpression(node.nodeId)),\n"
        code += "        UA_NODEID_NUMERIC(0, UA_NS0ID_HASPROPERTY),\n"
        code += "        UA_QUALIFIEDNAME(0, const_cast<char*>(\"\(propertyName)\")),\n"
        code += "        UA_NODEID_NUMERIC(0, UA_NS0ID_PROPERTYTYPE),\n"
        code += "        pattr,\n"
        code += "        nullptr,\n"
        code += "        nullptr\n"
        code += "    );\n"
        return code
    }

    private func generateReferenceTypeBegin(_ node: NodeSnapshot) -> String {
        var code = "    UA_ReferenceTypeAttributes attr = UA_ReferenceTypeAttributes_default;\n"
        code += commonAttributeLines(node)
        if node.isAbstract {
            code += "    attr.isAbstract = true;\n"
        }
        if node.symmetric {
            code += "    attr.symmetric = true;\n"
        }
        if !node.inverseName.isEmpty {
            code += "    attr.inverseName = \(localizedTextExpression(node.inverseName));\n"
        }
        code += "\n"

        let parent = supertypeId(of: node).map { nodeIdExpression($0) } ?? "UA_NODEID_NUMERIC(0, UA_NS0ID_REFERENCES)"
        return code + beginCall(node, nodeClass: "UA_NODECLASS_REFERENCETYPE", parent: parent,
                                reference: "UA_NODEID_NUMERIC(0, UA_NS0ID_HASSUBTYPE)",
                                typeDefinition: "UA_NODEID_NULL", attributesType: "UA_TYPES_REFERENCETYPEATTRIBUTES")
    }

    /// External-linkage callback (prototype in the header) so the node
    /// creation code in <base>.cpp can reference it.
    private func generateMethodCallback(from node: NodeSnapshot) -> String {
        var code = ""
        let callbackName = callbackFunctionName(ident(node))
        var scope = IdentifierScope(reserved: Self.callbackParameterNames.union(Self.reservedNames))

        code += "/**\n"
        code += " * @brief Callback implementation for \(escapeComment(node.displayName))\n"
        if !node.nodeDescription.isEmpty {
            code += " * @details \(escapeComment(node.nodeDescription))\n"
        }
        code += " */\n"

        code += "UA_StatusCode \(callbackName)(\n"
        code += callbackParameterList()
        code += ") {\n"
        code += "    // Suppress unused parameter warnings\n"
        code += "    (void)server; (void)sessionId; (void)sessionContext;\n"
        code += "    (void)methodId; (void)methodContext;\n"
        code += "    (void)objectId; (void)objectContext;\n"
        code += "    (void)inputSize; (void)input; (void)outputSize; (void)output;\n\n"

        if !node.inputArguments.isEmpty {
            code += "    // Input parameter validation\n"
            code += "    if (inputSize != \(node.inputArguments.count)) {\n"
            code += "        return UA_STATUSCODE_BADINVALIDARGUMENT;\n"
            code += "    }\n\n"

            for (i, arg) in node.inputArguments.enumerated() {
                let variable = scope.claim(localIdentifier(arg.name, fallback: "arg\(i)"))
                if arg.valueRank == -1, let typeName = builtinTypeName(for: arg.dataType),
                   let info = Self.builtinCppTypes[typeName] {
                    code += "    // Extract input[\(i)]: \(escapeComment(arg.name))\n"
                    code += "    if (!UA_Variant_hasScalarType(&input[\(i)], &UA_TYPES[\(info.uaType)])) {\n"
                    code += "        return UA_STATUSCODE_BADINVALIDARGUMENT;\n"
                    code += "    }\n"
                    code += "    const \(info.cpp) \(variable) = *static_cast<const \(info.cpp)*>(input[\(i)].data);\n"
                    code += "    (void)\(variable);\n\n"
                } else {
                    code += "    // Input[\(i)]: \(escapeComment(arg.name)) (array or structured value)\n"
                    code += "    const UA_Variant* \(variable) = &input[\(i)];\n"
                    code += "    (void)\(variable);\n\n"
                }
            }
        }

        code += "    //\n"
        code += "    // TODO: Implement method logic here\n"
        code += "    //\n\n"

        if !node.outputArguments.isEmpty {
            code += "    // Output parameter validation\n"
            code += "    if (outputSize != \(node.outputArguments.count)) {\n"
            code += "        return UA_STATUSCODE_BADINVALIDARGUMENT;\n"
            code += "    }\n\n"

            for (i, arg) in node.outputArguments.enumerated() {
                if arg.valueRank == -1, let typeName = builtinTypeName(for: arg.dataType),
                   let info = Self.builtinCppTypes[typeName] {
                    let variable = scope.claim(Self.join("result_", localIdentifier(arg.name, fallback: "value\(i)")))
                    code += "    // Set output[\(i)]: \(escapeComment(arg.name))\n"
                    code += "    \(info.cpp) \(variable) = {}; // TODO: Set actual value\n"
                    code += "    {\n"
                    code += "        UA_StatusCode rc = UA_Variant_setScalarCopy(&output[\(i)], &\(variable), &UA_TYPES[\(info.uaType)]);\n"
                    code += "        if (rc != UA_STATUSCODE_GOOD) {\n"
                    code += "            return rc;\n"
                    code += "        }\n"
                    code += "    }\n\n"
                } else {
                    code += "    // TODO: Set output[\(i)] (\(escapeComment(arg.name))) via UA_Variant_setScalarCopy / UA_Variant_setArrayCopy\n\n"
                }
            }
        }

        code += "    return UA_STATUSCODE_GOOD;\n"
        code += "}\n\n"

        return code
    }

    private func generateEnumType(from node: NodeSnapshot) -> String {
        var code = ""
        let name = ident(node)
        let fitsInt32 = node.enumValues.allSatisfy { $0.value >= Int64(Int32.min) && $0.value <= Int64(Int32.max) }

        code += "/**\n"
        code += " * @enum \(name)\n"
        if !node.nodeDescription.isEmpty {
            code += " * @brief \(escapeComment(node.nodeDescription))\n"
        }
        code += " */\n"
        code += "enum class \(name) : \(fitsInt32 ? "int32_t" : "int64_t") {\n"
        var scope = IdentifierScope()
        let entries = node.enumValues.enumerated().map { index, entry in
            let enumerator = scope.claim({
                let base = identifierBase(entry.name, digitPrefix: "_")
                return base.isEmpty ? "Value\(index)" : base
            }())
            let literal = fitsInt32 ? String(entry.value) : Self.int64Literal(entry.value)
            return "    \(enumerator) = \(literal)"
        }
        code += entries.joined(separator: ",\n")
        code += "\n};\n\n"
        return code
    }

    /// OptionSet: the bit positions as constants (the value type is the base UInteger).
    private func generateOptionSetType(from node: NodeSnapshot) -> String {
        let name = ident(node)
        var code = "/**\n"
        code += " * @brief Bits of the OptionSet \(name)\n"
        if !node.nodeDescription.isEmpty {
            code += " * \(escapeComment(node.nodeDescription))\n"
        }
        code += " */\n"
        code += "struct \(name) {\n"
        var scope = IdentifierScope(reserved: [name])
        for (index, entry) in node.enumValues.enumerated() where entry.value >= 0 && entry.value < 64 {
            let member = scope.claim({
                let base = identifierBase(entry.name, digitPrefix: "_")
                return base.isEmpty ? "Bit\(index)" : base
            }())
            code += "    static constexpr uint64_t \(member) = 1ULL << \(entry.value);\n"
        }
        code += "};\n\n"
        return code
    }

    private func generateDataTypeStruct(from node: NodeSnapshot) -> String {
        var code = ""
        let name = ident(node)

        code += "/**\n"
        code += " * @struct \(name)\n"
        if !node.nodeDescription.isEmpty {
            code += " * @brief \(escapeComment(node.nodeDescription))\n"
        }
        code += " */\n"
        code += "struct \(name) {\n"
        var scope = IdentifierScope(reserved: [name])
        for (index, field) in node.structureFields.enumerated() {
            let member = scope.claim({
                let base = identifierBase(field.name, digitPrefix: "_")
                return base.isEmpty ? "field\(index)" : base
            }())
            var type = builtinTypeName(for: field.dataType).flatMap { Self.builtinCppTypes[$0]?.cpp } ?? "UA_Variant"
            if field.valueRank >= 0 { type = "std::vector<\(type)>" }
            code += "    \(type) \(member);\(field.isOptional ? " // optional" : "")\n"
        }
        code += "};\n\n"
        return code
    }

    private func generateStructType(from node: NodeSnapshot) -> String {
        var code = ""
        let name = ident(node) + "Data"

        code += "/**\n"
        code += " * @struct \(name)\n"
        if !node.nodeDescription.isEmpty {
            code += " * @brief \(escapeComment(node.nodeDescription))\n"
        }
        code += " */\n"
        code += "struct \(name) {\n"

        var scope = IdentifierScope(reserved: [name])
        for ref in node.references where ref.isForward {
            let refId = referenceNumericId(ref.referenceType)
            guard refId == 46 || refId == 47, let child = nodeIndex[ref.targetNodeId] else { continue }
            let member = scope.claim(localIdentifier(qualifiedName(child.browseName).name, fallback: "member"))
            code += "    \(cppMemberType(for: child)) \(member);\n"
        }

        code += "};\n\n"
        return code
    }

    // Utility Methods

    private enum NodeIdKind {
        case numeric(UInt32)
        case string(String)
        case guid(String)
        case byteString(String)
    }

    private func parseNodeId(_ raw: String) -> (namespace: UInt16, kind: NodeIdKind) {
        var namespace: UInt16 = 0
        var rest = Substring(raw.trimmingCharacters(in: .whitespaces))
        if rest.hasPrefix("ns="), let semi = rest.firstIndex(of: ";"),
           let ns = UInt16(rest[rest.index(rest.startIndex, offsetBy: 3)..<semi]) {
            namespace = ns
            rest = rest[rest.index(after: semi)...]
        }
        if rest.hasPrefix("i=") { return (namespace, .numeric(UInt32(rest.dropFirst(2)) ?? 0)) }
        if rest.hasPrefix("s=") { return (namespace, .string(String(rest.dropFirst(2)))) }
        if rest.hasPrefix("g=") { return (namespace, .guid(String(rest.dropFirst(2)))) }
        if rest.hasPrefix("b=") { return (namespace, .byteString(String(rest.dropFirst(2)))) }
        return (namespace, .string(String(rest)))
    }

    /// Namespace index of a NodeId string as written in the file.
    private func namespaceIndex(of nodeId: String) -> UInt16 {
        parseNodeId(nodeId).namespace
    }

    /// open62541 C expression for a NodeId string. Non-allocating: string and
    /// byte identifiers point at static literals, so transient NodeIds never leak.
    /// Namespaces other than 0 go through `nsIndex()` (server-assigned index).
    private func nodeIdExpression(_ raw: String) -> String {
        let parsed = parseNodeId(NodeSetStandardIds.resolve(raw, aliases: aliases))
        let fileNamespace = parsed.namespace
        let ns = namespaceExpression(fileNamespace)
        switch parsed.kind {
        case .numeric(let id):
            return "UA_NODEID_NUMERIC(\(ns), \(id))"
        case .string(let identifier):
            return "UA_NODEID_STRING(\(ns), const_cast<char*>(\"\(escapeString(identifier))\"))"
        case .guid(let text):
            guard let guid = Self.parseGuid(text) else {
                return nodeIdExpression("ns=\(fileNamespace);s=g=\(text)")
            }
            return "UA_NODEID_GUID(\(ns), \(guidLiteral(guid)))"
        case .byteString(let base64):
            guard let data = Data(base64Encoded: base64) else {
                return nodeIdExpression("ns=\(fileNamespace);s=b=\(base64)")
            }
            return "[]() -> UA_NodeId { UA_NodeId id = UA_NODEID_NUMERIC(\(ns), 0); "
                + "id.identifierType = UA_NODEIDTYPE_BYTESTRING; "
                + "id.identifier.byteString.length = \(data.count); "
                + "id.identifier.byteString.data = (UA_Byte*)\"\(cByteLiteral(Array(data)))\"; return id; }()"
        }
    }

    private static func parseGuid(_ raw: String) -> (UInt32, UInt16, UInt16, [UInt8])? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("{") && text.hasSuffix("}") && text.count >= 2 {
            text = String(text.dropFirst().dropLast())
        }
        guard text.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return nil }
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map(\.count) == [8, 4, 4, 4, 12],
              let d1 = UInt32(parts[0], radix: 16),
              let d2 = UInt16(parts[1], radix: 16),
              let d3 = UInt16(parts[2], radix: 16) else { return nil }
        let tail = Array(parts[3] + parts[4])
        var bytes: [UInt8] = []
        for index in stride(from: 0, to: tail.count, by: 2) {
            guard let byte = UInt8(String(tail[index...index + 1]), radix: 16) else { return nil }
            bytes.append(byte)
        }
        return (d1, d2, d3, bytes)
    }

    private func guidLiteral(_ guid: (UInt32, UInt16, UInt16, [UInt8])) -> String {
        let data4 = guid.3.map { String(format: "0x%02XU", $0) }.joined(separator: ", ")
        return "UA_Guid{" + String(format: "0x%08XU, 0x%04XU, 0x%04XU", guid.0, guid.1, guid.2) + ", {\(data4)}}"
    }

    /// Split a browseName ("ns:name") into namespace index and name. NodeSet
    /// semantics: without a numeric prefix the name is in namespace 0
    /// (EURange, EnumStrings, "Default Binary", …).
    private func qualifiedName(_ browseName: String) -> (ns: UInt16, name: String) {
        let split = NodeSetXML.splitBrowseName(browseName)
        return (split.namespaceIndex, split.name)
    }

    /// Content of a C string literal. Besides quotes, backslashes and control
    /// characters, a "?" following "?" is escaped so no trigraph (e.g. "??/")
    /// can form in C++14 builds.
    private func escapeString(_ str: String) -> String {
        var out = ""
        out.unicodeScalars.reserveCapacity(str.unicodeScalars.count)
        var previousWasQuestion = false
        for scalar in str.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "?": out += previousWasQuestion ? "\\?" : "?"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    // Fixed-width octal: unlike \x it never eats following digits.
                    out += String(format: "\\%03o", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
            previousWasQuestion = scalar == "?"
        }
        return out
    }

    /// Byte string literal content: printable ASCII verbatim, everything else octal.
    private func cByteLiteral(_ bytes: [UInt8]) -> String {
        var out = ""
        for byte in bytes {
            switch byte {
            case UInt8(ascii: "\\"): out += "\\\\"
            case UInt8(ascii: "\""): out += "\\\""
            case UInt8(ascii: "?"): out += "\\?"
            case 0x20...0x7E: out.unicodeScalars.append(Unicode.Scalar(byte))
            default: out += String(format: "\\%03o", UInt32(byte))
            }
        }
        return out
    }

    /// Neutralize a user string used inside a generated C/C++ comment so it can
    /// neither close a block comment, continue a line comment onto the next
    /// line (backslash-newline, also via the "??/" trigraph), nor break a line.
    private func escapeComment(_ str: String) -> String {
        var out = ""
        var previousWasQuestion = false
        for scalar in str.unicodeScalars {
            switch scalar {
            case "\\":
                out += "/"
            case "?":
                out += previousWasQuestion ? " ?" : "?"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F
                    || scalar == "\u{85}" || scalar == "\u{2028}" || scalar == "\u{2029}" {
                    out += " "
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
            previousWasQuestion = scalar == "?"
        }
        return out
            .replacingOccurrences(of: "*/", with: "* /")
            .replacingOccurrences(of: "/*", with: "/ *")
    }

    /// Validate a user-editable value against a numeric C target type and emit a
    /// safe literal, falling back to zero when it is not representable.
    private func cIntegerLiteral<T: FixedWidthInteger>(_ value: String, as _: T.Type) -> String {
        guard let n = T(value.trimmingCharacters(in: .whitespaces)) else { return "0" }
        switch (T.isSigned, T.bitWidth) {
        case (true, 64): return Self.int64Literal(Int64(n))
        case (false, 64): return "\(n)ULL"
        case (false, 32): return "\(n)U"
        default: return String(n)
        }
    }

    private static func int64Literal(_ value: Int64) -> String {
        value == Int64.min ? "(-9223372036854775807LL - 1)" : "\(value)LL"
    }

    private func cFloatingLiteral<T: BinaryFloatingPoint & LosslessStringConvertible>(_ value: String, as _: T.Type) -> String {
        guard let n = T(value.trimmingCharacters(in: .whitespaces)), n.isFinite else { return "0.0" }
        let text = n.description
        // Guarantee a floating literal so an "f" suffix stays valid C++.
        return text.contains(".") || text.contains("e") ? text : text + ".0"
    }

    private func cppMemberType(for node: NodeSnapshot) -> String {
        if node.nodeClass == .method {
            return "std::function<UA_StatusCode()>"
        }
        guard !node.dataType.isEmpty else {
            return "void*"
        }
        let base = builtinTypeName(for: node.dataType).flatMap { Self.builtinCppTypes[$0]?.cpp } ?? "UA_Variant"
        let isArray = NodeSetValueFormat.isArray(valueRank: node.valueRank, flag: node.valueIsArray)
        return isArray ? "std::vector<\(base)>" : base
    }

    /// DataType text (alias, standard name, local type name or NodeId) → NodeId.
    private func resolveDataType(_ dataType: String) -> String {
        let trimmed = dataType.trimmingCharacters(in: .whitespaces)
        let resolved = NodeSetStandardIds.resolve(trimmed, aliases: aliases)
        if NodeSetStandardIds.isNodeId(resolved) { return resolved }
        // Name of a DataType modeled in this set.
        return localDataTypeIds[trimmed] ?? resolved
    }

    // References

    /// ns=0 numeric id of a reference type given as name, alias or NodeId (cached).
    private func referenceNumericId(_ referenceType: String) -> UInt32? {
        placer.referenceNumericId(referenceType)
    }

    private func referenceTypeExpression(_ referenceType: String) -> String {
        if let id = referenceNumericId(referenceType) { return "UA_NODEID_NUMERIC(0, \(id))" }
        return nodeIdExpression(NodeSetStandardIds.resolve(referenceType, aliases: aliases))
    }

    private func supertypeId(of node: NodeSnapshot) -> String? {
        placer.supertypeId(of: node)
    }

    private func typeDefinitionId(of node: NodeSnapshot) -> String? {
        placer.typeDefinitionId(of: node)
    }

    /// Parent + reference used to add an instance node (NodeSetPlacement:
    /// ParentNodeId, inverse, forward reference; encodings without parent;
    /// otherwise NodeSetPlacement.fallbackPlacement, as the simulation server does).
    private func placement(for node: NodeSnapshot)
        -> (parent: String, reference: String, referenceId: UInt32?, parentId: String?) {
        switch placer.resolution(of: node) {
        case .placed(let parentId, let referenceType, _):
            return (nodeIdExpression(parentId), referenceTypeExpression(referenceType),
                    referenceNumericId(referenceType), parentId)
        case .outsideHierarchy:
            return ("UA_NODEID_NULL", "UA_NODEID_NULL", nil, nil)
        case .objectsFallback:
            // Same fallback as the XML export; a top-level Method needs
            // HasComponent or open62541's Call rejects it (BadMethodInvalid).
            let fallback = NodeSetPlacement.fallbackPlacement(for: node.nodeClass)
            return (ns0Expression(fallback.parentId), ns0Expression(fallback.referenceType),
                    referenceNumericId(fallback.referenceType), nil)
        }
    }

    /// Readable UA_NS0ID_ constant for the standard nodes used as fallback.
    private func ns0Expression(_ nodeId: String) -> String {
        let names = ["i=85": "UA_NS0ID_OBJECTSFOLDER", "i=87": "UA_NS0ID_VIEWSFOLDER",
                     "i=35": "UA_NS0ID_ORGANIZES", "i=47": "UA_NS0ID_HASCOMPONENT"]
        guard let name = names[nodeId] else { return nodeIdExpression(nodeId) }
        return "UA_NODEID_NUMERIC(0, \(name))"
    }

    /// Parent NodeId used by addNode_begin (supertype for types), nil if none.
    private func placementParentId(for node: NodeSnapshot) -> String? {
        if Self.isTypeClass(node.nodeClass) { return supertypeId(of: node) }
        return placer.resolution(of: node).parentId
    }

    /// Reference type of `placementParentId` (as written in the model).
    private func placementReferenceType(for node: NodeSnapshot) -> String? {
        if Self.isTypeClass(node.nodeClass) { return supertypeId(of: node) == nil ? nil : "i=45" }
        return placer.resolution(of: node).referenceType
    }

    // Creation Order

    /// Topological creation order: parents before children, supertypes and
    /// type definitions before instances, DataTypes before their users.
    /// Ties keep the class order (types first); cycles fall back to that order.
    private func orderNodesForCreation(_ nodes: [NodeSnapshot]) -> [NodeSnapshot] {
        let order: [EditableNodeClass] = [
            .dataType, .referenceType, .objectType, .variableType,
            .object, .variable, .method, .view
        ]
        let base = nodes.enumerated().sorted { lhs, rhs in
            let a = order.firstIndex(of: lhs.element.nodeClass) ?? order.count
            let b = order.firstIndex(of: rhs.element.nodeClass) ?? order.count
            return a != b ? a < b : lhs.offset < rhs.offset
        }.map(\.element)
        // The preferred order may break parent-before-child where instance
        // declarations form cycles (recursive or mutually referencing types);
        // a second pass with the hard dependencies alone restores it while
        // keeping the preferred order wherever it is already valid.
        let preferred = topologicalOrder(base) { self.hardCreationDependencies(of: $0) + self.declarationDependencies(of: $0) }
        return topologicalOrder(preferred, dependencies: hardCreationDependencies(of:))
    }

    /// Nodes that must exist before `node` is added: its parent / supertype,
    /// type definition and data types. Other references are added after all
    /// nodes, so they impose no order.
    private func hardCreationDependencies(of node: NodeSnapshot) -> [String] {
        var ids: [String] = []
        if let parent = placementParentId(for: node) { ids.append(parent) }
        if let typeId = typeDefinitionId(of: node) { ids.append(typeId) }
        // Custom reference types used for the placement.
        if let refType = placementReferenceType(for: node) {
            ids.append(NodeSetStandardIds.resolve(refType, aliases: aliases))
        }
        if !node.dataType.isEmpty { ids.append(resolveDataType(node.dataType)) }
        for arg in node.inputArguments + node.outputArguments { ids.append(resolveDataType(arg.dataType)) }
        for field in node.structureFields { ids.append(resolveDataType(field.dataType)) }
        return ids
    }

    /// Instances after the instance declarations of their type definition,
    /// except declarations of a type the node itself belongs to (recursive
    /// types such as FunctionalGroupType) and the node's own subtree.
    private func declarationDependencies(of node: NodeSnapshot) -> [String] {
        guard node.nodeClass == .object || node.nodeClass == .variable,
              let typeId = typeDefinitionId(of: node),
              !placementAncestors(of: node).contains(typeId) else { return [] }
        let own = Set(typeDescendants(of: node.nodeId))
        return typeDescendants(of: typeId).filter { $0 != node.nodeId && !own.contains($0) }
    }

    /// Placement parents up to the root (cycle-safe).
    private func placementAncestors(of node: NodeSnapshot) -> Set<String> {
        var result: Set<String> = []
        var current = placementParentId(for: node)
        while let id = current, result.insert(id).inserted {
            current = nodeIndex[id].flatMap { placementParentId(for: $0) }
        }
        return result
    }

    /// All instance nodes below `typeId` in the placement hierarchy (cycle-safe, cached).
    private func typeDescendants(of typeId: String) -> [String] {
        if let cached = typeDescendantsCache[typeId] { return cached }
        var result: [String] = []
        var visited: Set<String> = [typeId]
        var queue = childrenByParent[typeId] ?? []
        while let next = queue.popLast() {
            guard visited.insert(next).inserted else { continue }
            result.append(next)
            queue += childrenByParent[next] ?? []
        }
        typeDescendantsCache[typeId] = result
        return result
    }

    /// Stable depth-first topological sort (iterative; back edges of cycles are ignored).
    private func topologicalOrder(_ items: [NodeSnapshot],
                                  dependencies: (NodeSnapshot) -> [String]) -> [NodeSnapshot] {
        let position = Dictionary(items.enumerated().map { ($0.element.nodeId, $0.offset) },
                                  uniquingKeysWith: { first, _ in first })
        let edges: [[Int]] = items.enumerated().map { index, node in
            Array(Set(dependencies(node).compactMap { position[$0] }.filter { $0 != index })).sorted()
        }
        var state = [UInt8](repeating: 0, count: items.count)  // 0 new, 1 active, 2 done
        var result: [NodeSnapshot] = []
        result.reserveCapacity(items.count)

        for root in items.indices where state[root] == 0 {
            var stack: [(index: Int, next: Int)] = [(root, 0)]
            state[root] = 1
            while let top = stack.last {
                if top.next < edges[top.index].count {
                    stack[stack.count - 1].next += 1
                    let dependency = edges[top.index][top.next]
                    if state[dependency] == 0 {
                        state[dependency] = 1
                        stack.append((dependency, 0))
                    }
                } else {
                    stack.removeLast()
                    state[top.index] = 2
                    result.append(items[top.index])
                }
            }
        }
        return result
    }

    private func calculateStatistics(_ nodeSet: NodeSetSnapshot, headerContent: String, sourceContent: String) -> CppCodeGeneratorResult.GenerationStatistics {
        let methods = nodeSet.nodes.filter { $0.nodeClass == .method }.count
        let types = nodeSet.nodes.filter { $0.nodeClass == .objectType || $0.nodeClass == .variableType || $0.nodeClass == .dataType }.count
        let variables = nodeSet.nodes.filter { $0.nodeClass == .variable }.count
        let objects = nodeSet.nodes.filter { $0.nodeClass == .object }.count

        let totalLines = headerContent.components(separatedBy: "\n").count +
            sourceContent.components(separatedBy: "\n").count

        return CppCodeGeneratorResult.GenerationStatistics(
            totalMethods: methods,
            totalTypes: types,
            totalVariables: variables,
            totalObjects: objects,
            linesOfCode: totalLines
        )
    }
}

// Extension for Easy Generation

extension EditableNodeSet {
    /// Generate C++ code from this NodeSet
    func generateCppCode(configuration: CppCodeGeneratorConfiguration = .default) -> CppCodeGeneratorResult {
        CppCodeGenerator(configuration: configuration).generate(from: self)
    }

    /// Generate off the main actor (the state is snapshotted here). Cancellable.
    func generateCppCodeInBackground(configuration: CppCodeGeneratorConfiguration = .default) async throws -> CppCodeGeneratorResult {
        try await CppCodeGenerator.generateInBackground(snapshot(), configuration: configuration)
    }
}
