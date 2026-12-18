//
//  NodeSetProject.swift
//  OPC_player
//
//  The Professional NodeSet Editor's document: plain nodes by category plus
//  the modeled elements (structures, enumerations, events, alarms, state
//  machines, programs, interfaces) that the export lowers into nodes, and
//  the companion specifications the model depends on.
//  Author: Lucas Abdulwahed
//

import Foundation

@MainActor
@Observable
final class NodeSetProject: Identifiable {
    let id = UUID()
    var name: String { didSet { noteNodeSetModelChange() } }
    var version: String { didSet { noteNodeSetModelChange() } }
    var publicationDate: Date { didSet { noteNodeSetModelChange() } }
    var createdAt: Date
    var modifiedAt: Date

    // Namespaces
    var namespaceUris: [String] { didSet { noteNodeSetModelChange() } }
    /// Index of the model's own namespace in `namespaceUris` (normally 1).
    var modelNamespaceIndex: Int = 1 { didSet { noteNodeSetModelChange() } }
    var aliases: [EditableAlias] { didSet { noteNodeSetModelChange() } }
    var requiredModels: [EditableRequiredModel] { didSet { noteNodeSetModelChange() } }
    /// Further `<Model>` entries, attributes of the main `<Model>` without a
    /// dedicated field and `<Extensions>` of an imported file.
    var additionalModels: [NodeSetModelInfo] = [] { didSet { noteNodeSetModelChange() } }
    var modelExtraAttributes: [NodeSetXMLAttribute] = [] { didSet { noteNodeSetModelChange() } }
    var extensionsXml: String? { didSet { noteNodeSetModelChange() } }

    /// The model URI is the model namespace entry of the table, so the two
    /// cannot drift apart.
    var namespaceUri: String {
        get { namespaceUris.indices.contains(modelNamespaceIndex) ? namespaceUris[modelNamespaceIndex] : "" }
        set {
            if namespaceUris.indices.contains(modelNamespaceIndex) {
                namespaceUris[modelNamespaceIndex] = newValue
            } else {
                namespaceUris.append(newValue)
                modelNamespaceIndex = namespaceUris.count - 1
            }
        }
    }

    // Types
    var objectTypes: [EditableNode] = [] { didSet { noteNodeSetModelChange() } }
    var variableTypes: [EditableNode] = [] { didSet { noteNodeSetModelChange() } }
    var referenceTypes: [EditableNode] = [] { didSet { noteNodeSetModelChange() } }
    var dataTypes: [EditableNode] = [] { didSet { noteNodeSetModelChange() } }

    // Advanced Data Types
    var structures: [EditableStructuredDataType] = [] { didSet { noteNodeSetModelChange() } }
    var enumerations: [EditableEnumeration] = [] { didSet { noteNodeSetModelChange() } }
    var optionSets: [EditableEnumeration] = [] { didSet { noteNodeSetModelChange() } }

    // Methods
    var methods: [EditableNode] = [] { didSet { noteNodeSetModelChange() } }

    // Events & Alarms
    var eventTypes: [EditableEventType] = [] { didSet { noteNodeSetModelChange() } }
    var alarmTypes: [EditableAlarmType] = [] { didSet { noteNodeSetModelChange() } }

    // State Machines
    var stateMachines: [EditableStateMachine] = [] { didSet { noteNodeSetModelChange() } }

    // Programs
    var programs: [EditableProgram] = [] { didSet { noteNodeSetModelChange() } }

    // Interfaces
    var interfaces: [EditableInterface] = [] { didSet { noteNodeSetModelChange() } }

    // Instances
    var objects: [EditableNode] = [] { didSet { noteNodeSetModelChange() } }
    var variables: [EditableNode] = [] { didSet { noteNodeSetModelChange() } }

    /// Companion specifications the model builds on (read-only catalogs).
    var dependencies: [NodeSetProjectDependency] = [] { didSet { noteNodeSetModelChange() } }

    /// Problems found while opening the file (e.g. an outdated embedded model).
    @ObservationIgnored var openWarnings: [String] = []

    // Node ID counter
    @ObservationIgnored private var nextNodeId: Int = 1001

    init(name: String, namespaceUri: String, version: String) {
        self.name = name
        self.version = version
        self.publicationDate = Date()
        self.createdAt = Date()
        self.modifiedAt = Date()
        self.namespaceUris = [NodeSetStandardIds.opcUaNamespaceUri, namespaceUri]
        self.aliases = EditableNodeSet.defaultAliases()
        self.requiredModels = [
            EditableRequiredModel(
                modelUri: NodeSetStandardIds.opcUaNamespaceUri,
                version: "1.05.03",
                publicationDate: "2023-12-15T00:00:00Z"
            )
        ]
    }

    /// Open a parsed NodeSet. A file saved by this editor carries the modeled
    /// elements (see NodeSetProjectArchive); they are restored as structures,
    /// state machines, … instead of the plain nodes they were exported as.
    init(from parsed: NodeSetParser.ParsedNodeSet) {
        // Same mapping as the NodeSet editor's import (namespace table with
        // ns=0, model namespace from the first <Model>, its PublicationDate,
        // modelling rules, verbatim XML parts).
        let imported = EditableNodeSet(from: parsed)
        let archive = NodeSetProjectArchive.extract(from: parsed.extensionsXml)
        self.name = imported.name
        self.version = imported.version
        self.publicationDate = imported.publicationDate
        self.createdAt = parsed.parseDate
        self.modifiedAt = Date()
        // Index = namespace index: ns=0 first, then the file's ns=1, ns=2, ...
        self.namespaceUris = imported.namespaceUris.sorted { $0.index < $1.index }.map(\.uri)
        self.modelNamespaceIndex = imported.modelNamespaceIndex
        self.aliases = imported.aliases
        self.requiredModels = imported.requiredModels
        self.additionalModels = imported.additionalModels
        self.modelExtraAttributes = imported.modelExtraAttributes
        self.extensionsXml = archive.remainingExtensions

        var nodes = imported.nodes
        if let model = archive.model {
            if let lowered = NodeSetProjectArchive.loweredNodes(of: model, in: nodes) {
                nodes.removeAll { lowered.contains($0.id) }
                restoreModel(model)
            } else {
                openWarnings.append(String(localized: "The project data saved in this file does not match its nodes (the file was probably changed by another tool). Structures, events, state machines and other modeled elements are opened as plain nodes."))
            }
        }
        for node in nodes {
            append(node)
        }
        migrateLegacyTypeRelations()
        reseedNodeIdCounter()
    }

    /// Namespace of new NodeIds and BrowseNames: the model namespace (at
    /// least 1), so imported files whose model is not ns=1 stay consistent.
    var idNamespace: Int { max(modelNamespaceIndex, 1) }

    /// BrowseName `name` in the model namespace.
    func modelBrowseName(_ name: String) -> String { "\(idNamespace):\(name)" }

    /// Next free `ns=<model>;i=N` id; ids already used by any node are skipped.
    func generateNodeId() -> String {
        let prefix = "ns=\(idNamespace);i="
        let occupied = Set(allNodeIdsIncludingNested)
        var candidate = nextNodeId
        while occupied.contains(prefix + String(candidate)) {
            candidate += 1
        }
        nextNodeId = candidate + 1
        return prefix + String(candidate)
    }

    /// Move the counter past the highest `ns=<model>;i=N` in use (never backwards).
    func reseedNodeIdCounter() {
        let prefix = "ns=\(idNamespace);i="
        let highest = allNodeIdsIncludingNested.compactMap { id -> Int? in
            guard id.hasPrefix(prefix) else { return nil }
            return Int(id.dropFirst(prefix.count))
        }.max() ?? 1000
        nextNodeId = max(nextNodeId, highest + 1)
    }

    /// Unused name in the model: `base`, `base2`, `base3`, … (compared with
    /// the local BrowseNames of all nodes and element names).
    func uniqueName(_ base: String) -> String {
        var existing = Set(allGenericNodes.map { NodeSetXML.localBrowseName($0.browseName) })
        existing.formUnion(structures.map(\.name))
        existing.formUnion((enumerations + optionSets).map(\.name))
        existing.formUnion(eventTypes.map(\.name))
        existing.formUnion(alarmTypes.map(\.name))
        existing.formUnion(stateMachines.map(\.name))
        existing.formUnion(programs.map(\.name))
        existing.formUnion(interfaces.map(\.name))
        return NodeSetNodeIds.uniqueName(base, existing: existing)
    }

    var totalNodeCount: Int {
        objectTypes.count + variableTypes.count + referenceTypes.count +
        dataTypes.count + structures.count + enumerations.count +
        optionSets.count + methods.count + eventTypes.count +
        alarmTypes.count + stateMachines.count + programs.count +
        interfaces.count + objects.count + variables.count
    }

    /// The plain nodes of all categories.
    var allGenericNodes: [EditableNode] {
        objectTypes + variableTypes + referenceTypes + dataTypes + methods + objects + variables
    }

    var allNodeIds: [String] {
        var ids: [String] = []
        ids += objectTypes.map { $0.nodeId }
        ids += variableTypes.map { $0.nodeId }
        ids += referenceTypes.map { $0.nodeId }
        ids += dataTypes.map { $0.nodeId }
        ids += structures.map { $0.nodeId }
        ids += enumerations.map { $0.nodeId }
        ids += optionSets.map { $0.nodeId }
        ids += methods.map { $0.nodeId }
        ids += eventTypes.map { $0.nodeId }
        ids += alarmTypes.map { $0.nodeId }
        ids += stateMachines.map { $0.nodeId }
        ids += programs.map { $0.nodeId }
        ids += interfaces.map { $0.nodeId }
        ids += objects.map { $0.nodeId }
        ids += variables.map { $0.nodeId }
        return ids
    }

    /// All NodeIds that end up in the export: elements plus their states,
    /// transitions, properties, variables and members with an own NodeId.
    var allNodeIdsIncludingNested: [String] {
        var ids = allNodeIds
        for sm in stateMachines {
            ids += sm.states.map(\.nodeId)
            ids += sm.transitions.map(\.nodeId)
        }
        for event in eventTypes { ids += event.properties.map(\.nodeId) }
        for alarm in alarmTypes { ids += alarm.properties.map(\.nodeId) }
        for program in programs {
            ids += (program.inputVariables + program.outputVariables).map(\.nodeId)
        }
        for interface in interfaces {
            ids += interface.properties.map(\.nodeId)
            ids += interface.methods.map(\.nodeId)
        }
        return ids.filter { !$0.isEmpty }
    }

    func append(_ node: EditableNode) {
        switch node.nodeClass {
        case .objectType: objectTypes.append(node)
        case .variableType: variableTypes.append(node)
        case .referenceType: referenceTypes.append(node)
        case .dataType: dataTypes.append(node)
        case .method: methods.append(node)
        case .object, .view: objects.append(node)  // Views go with objects
        case .variable: variables.append(node)
        }
    }

    var aliasMap: [String: String] {
        NodeSetStandardIds.aliasMap(aliases.map { ($0.name, $0.nodeId) })
    }

    // Merge

    /// What a merge did, for the user feedback.
    struct MergeResult: Equatable {
        var added = 0
        var skipped = 0
        /// The first skipped NodeIds (at most 20).
        var skippedNodeIds: [String] = []
        var addedNamespaces: [String] = []
    }

    /// Merge another NodeSet: its namespace indices are remapped onto this
    /// project's namespace table (missing URIs appended), aliases and required
    /// models are merged, nodes with an existing NodeId are skipped, and the
    /// NodeId counter is reseeded so new nodes never collide with merged ones.
    @discardableResult
    func merge(from parsed: NodeSetParser.ParsedNodeSet) -> MergeResult {
        var result = MergeResult()
        // File ns=k (k >= 1) is parsed.namespaceUris[k - 1].
        var namespaceMap: [Int: Int] = [0: 0]
        for (offset, uri) in parsed.namespaceUris.enumerated() {
            if let existing = namespaceUris.firstIndex(of: uri) {
                namespaceMap[offset + 1] = existing
            } else {
                namespaceUris.append(uri)
                namespaceMap[offset + 1] = namespaceUris.count - 1
                result.addedNamespaces.append(uri)
            }
        }
        let remapper = NodeSetNamespaceRemapper(map: namespaceMap)

        // Aliases: add new ones; a name that already means something else here
        // is replaced by its (remapped) NodeId in the merged nodes.
        var inlinedAliases: [String: String] = [:]
        for (name, target) in parsed.aliases.sorted(by: { $0.key < $1.key }) {
            let mapped = remapper.nodeId(target)
            if let existing = aliases.first(where: { $0.name == name }) {
                if existing.nodeId != mapped { inlinedAliases[name] = mapped }
            } else {
                aliases.append(EditableAlias(name: name, nodeId: mapped))
            }
        }

        for model in parsed.models.prefix(1) {
            for req in model.requiredModels where !requiredModels.contains(where: { $0.modelUri == req.modelUri }) {
                requiredModels.append(EditableRequiredModel(
                    modelUri: req.modelUri, version: req.version, publicationDate: req.publicationDate,
                    extraAttributes: req.extraAttributes))
            }
        }

        let aliasMap = NodeSetStandardIds.aliasMap(aliases.map { ($0.name, $0.nodeId) })
        var occupied = Set(allNodeIdsIncludingNested)
        for node in parsed.nodes {
            let editableNode = EditableNode(from: node)
            remapper.apply(to: editableNode, inlinedAliases: inlinedAliases, aliases: aliases)
            editableNode.adoptModellingRule(aliases: aliasMap)
            guard occupied.insert(editableNode.nodeId).inserted else {
                result.skipped += 1
                if result.skippedNodeIds.count < 20 { result.skippedNodeIds.append(editableNode.nodeId) }
                continue
            }
            append(editableNode)
            result.added += 1
        }

        migrateLegacyTypeRelations()
        reseedNodeIdCounter()
        modifiedAt = Date()
        return result
    }

    // Legacy data

    /// Earlier versions stored the supertype of a type and the type of an
    /// object in ParentNodeId (exported as an invalid ParentNodeId on types
    /// and a wrong parent on objects). Move such values into HasSubtype /
    /// HasTypeDefinition, where the export expects them.
    func migrateLegacyTypeRelations() {
        let aliases = aliasMap
        let defaultSupertypes: Set<String> = ["i=58", "i=62", "i=31", "i=24", "i=22", "i=29", ""]
        for node in objectTypes + variableTypes + referenceTypes + dataTypes where !node.parentNodeId.isEmpty {
            let current = node.supertypeId(aliases: aliases)
            if current != node.parentNodeId && defaultSupertypes.contains(current) {
                node.setSupertype(node.parentNodeId, aliases: aliases)
            }
            node.parentNodeId = ""
        }
        // Only objects that are not really placed under that type: an
        // instance declaration of a type has a reference between the two.
        let objectTypeIds = Set(objectTypes.map(\.nodeId)).union(["i=58", "i=61"])
        let typesById = Dictionary(objectTypes.map { ($0.nodeId, $0) }, uniquingKeysWith: { first, _ in first })
        for object in objects where objectTypeIds.contains(object.parentNodeId) {
            let parent = object.parentNodeId
            let linked = object.references.contains { $0.targetNodeId == parent && !NodeSetStandardIds.isReferenceType($0.referenceType, 40, aliases: aliases) }
                || typesById[parent]?.references.contains { $0.targetNodeId == object.nodeId } == true
            guard !linked else { continue }
            let current = object.typeDefinitionId(aliases: aliases)
            if current.isEmpty || current == "i=58" {
                object.setTypeDefinition(object.parentNodeId, aliases: aliases)
            }
            object.parentNodeId = ""
        }
    }

    // Lookup

    /// The plain node with this NodeId.
    func genericNode(withId nodeId: String) -> EditableNode? {
        allGenericNodes.first { $0.nodeId == nodeId }
    }

    // Renaming NodeIds

    /// Change a NodeId everywhere in the project: the node or element itself
    /// and every reference to it (references, ParentNodeId, DataTypes of
    /// nodes, fields, arguments and properties, supertypes, state machine
    /// transitions, aliases). Returns the number of updated uses.
    @discardableResult
    func renameNodeId(from old: String, to new: String) -> Int {
        guard !old.isEmpty, !new.isEmpty, old != new else { return 0 }
        var count = 0
        func mapped(_ value: String) -> String? {
            guard !value.isEmpty, NodeSetNodeIds.same(value, old) else { return nil }
            count += 1
            return new
        }

        // Plain nodes share the classic editor's logic.
        let scratch = EditableNodeSet(name: name, namespaceUri: namespaceUri, version: version)
        scratch.aliases = aliases
        scratch.nodes = allGenericNodes
        count += scratch.renameNodeId(from: old, to: new)

        for structure in structures {
            if structure.nodeId == old { structure.nodeId = new }
            if let value = mapped(structure.baseType) { structure.baseType = value }
            for field in structure.fields { if let value = mapped(field.dataType) { field.dataType = value } }
        }
        for enumeration in enumerations + optionSets where enumeration.nodeId == old {
            enumeration.nodeId = new
        }
        for event in eventTypes {
            if event.nodeId == old { event.nodeId = new }
            if let value = mapped(event.baseEventType) { event.baseEventType = value }
            for property in event.properties {
                if property.nodeId == old { property.nodeId = new }
                if let value = mapped(property.dataType) { property.dataType = value }
            }
        }
        for alarm in alarmTypes {
            if alarm.nodeId == old { alarm.nodeId = new }
            for property in alarm.properties {
                if property.nodeId == old { property.nodeId = new }
                if let value = mapped(property.dataType) { property.dataType = value }
            }
        }
        for sm in stateMachines {
            if sm.nodeId == old { sm.nodeId = new }
            if let value = mapped(sm.initialState) { sm.initialState = value }
            for state in sm.states {
                if state.nodeId == old { state.nodeId = new }
                if let value = mapped(state.subStateMachineNodeId) { state.subStateMachineNodeId = value }
            }
            for transition in sm.transitions {
                if transition.nodeId == old { transition.nodeId = new }
                if let value = mapped(transition.fromState) { transition.fromState = value }
                if let value = mapped(transition.toState) { transition.toState = value }
                if let value = mapped(transition.hasCause) { transition.hasCause = value }
                if let value = mapped(transition.hasEffect) { transition.hasEffect = value }
            }
        }
        for program in programs {
            if program.nodeId == old { program.nodeId = new }
            for variable in program.inputVariables + program.outputVariables + program.inOutVariables
                + program.localVariables {
                if variable.nodeId == old { variable.nodeId = new }
                if let value = mapped(variable.dataType) { variable.dataType = value }
            }
        }
        for interface in interfaces {
            if interface.nodeId == old { interface.nodeId = new }
            interface.baseInterfaces = interface.baseInterfaces.map { mapped($0) ?? $0 }
            for property in interface.properties {
                if property.nodeId == old { property.nodeId = new }
                if let value = mapped(property.dataType) { property.dataType = value }
            }
            for method in interface.methods {
                if method.nodeId == old { method.nodeId = new }
                for argument in method.inputArguments + method.outputArguments {
                    if let value = mapped(argument.dataType) { argument.dataType = value }
                }
            }
        }
        reseedNodeIdCounter()
        modifiedAt = Date()
        return count
    }

    /// References to plain nodes that point at removed NodeIds are dropped,
    /// ParentNodeIds cleared (referential integrity after a deletion).
    func removeReferences(to removedIds: Set<String>) {
        guard !removedIds.isEmpty else { return }
        let surviving = Set(allNodeIdsIncludingNested)
        let gone = removedIds.subtracting(surviving)
        guard !gone.isEmpty else { return }
        for node in allGenericNodes {
            if node.references.contains(where: { gone.contains($0.targetNodeId) }) {
                node.references.removeAll { gone.contains($0.targetNodeId) }
            }
            if gone.contains(node.parentNodeId) { node.parentNodeId = "" }
        }
        for sm in stateMachines {
            for transition in sm.transitions {
                if gone.contains(transition.hasCause) { transition.hasCause = "" }
                if gone.contains(transition.hasEffect) { transition.hasEffect = "" }
            }
        }
        for interface in interfaces where interface.baseInterfaces.contains(where: gone.contains) {
            interface.baseInterfaces.removeAll { gone.contains($0) }
        }
    }

    // Dependencies

    enum DependencyError: LocalizedError {
        case noModel
        case alreadyAdded(String)
        case isProjectModel

        var errorDescription: String? {
            switch self {
            case .noModel:
                return String(localized: "The file does not declare a model (<Models>), so it cannot be used as a specification.")
            case .alreadyAdded(let uri):
                return String(localized: "The specification \(uri) is already part of the project.")
            case .isProjectModel:
                return String(localized: "This file describes the project's own model and cannot be added as a specification.")
            }
        }
    }

    /// Add a companion specification as dependency: its model becomes a
    /// RequiredModel, its namespace URI is added to the table, and its nodes
    /// form a read-only catalog for the pickers (never exported). Loading the
    /// file of an already listed but unloaded dependency fills its catalog.
    @discardableResult
    func addDependency(from parsed: NodeSetParser.ParsedNodeSet, name: String? = nil) throws(DependencyError) -> NodeSetProjectDependency {
        guard let model = parsed.models.first else { throw .noModel }
        guard model.modelUri != namespaceUri else { throw .isProjectModel }
        if let existing = dependencies.first(where: { $0.modelUri == model.modelUri }), existing.isLoaded {
            throw .alreadyAdded(model.modelUri)
        }

        var namespaceMap: [Int: Int] = [0: 0]
        for (offset, uri) in parsed.namespaceUris.enumerated() {
            if let existing = namespaceUris.firstIndex(of: uri) {
                namespaceMap[offset + 1] = existing
            } else {
                namespaceUris.append(uri)
                namespaceMap[offset + 1] = namespaceUris.count - 1
            }
        }
        let remapper = NodeSetNamespaceRemapper(map: namespaceMap)

        // The model itself and the models it requires (transitively needed).
        let required = [(model.modelUri, model.version, model.publicationDate)]
            + model.requiredModels.map { ($0.modelUri, $0.version, $0.publicationDate) }
        for (uri, version, date) in required where uri != namespaceUri {
            if let existing = requiredModels.first(where: { $0.modelUri == uri }) {
                if existing.version == nil, let version { existing.version = version }
                if existing.publicationDate == nil, let date { existing.publicationDate = date }
            } else {
                requiredModels.append(EditableRequiredModel(modelUri: uri, version: version, publicationDate: date))
            }
        }

        let fileAliases = parsed.aliases
        let catalog = parsed.nodes.map { node in
            let supertype = node.references.first {
                !$0.isForward && NodeSetStandardIds.isReferenceType($0.referenceType, 45, aliases: fileAliases)
            }.map { remapper.nodeId(fileAliases[$0.targetNodeId] ?? $0.targetNodeId) } ?? ""
            return NodeSetProjectDependency.CatalogEntry(
                nodeId: remapper.nodeId(node.nodeId),
                browseName: remapper.qualifiedName(node.browseName),
                displayName: node.displayName,
                nodeClass: EditableNodeClass(from: node.nodeClass),
                supertypeId: supertype)
        }
        let dependency = NodeSetProjectDependency(
            name: name ?? parsed.sourceFile.replacingOccurrences(of: ".xml", with: ""),
            modelUri: model.modelUri, version: model.version, publicationDate: model.publicationDate,
            fileName: parsed.sourceFile, catalog: catalog)
        if let index = dependencies.firstIndex(where: { $0.modelUri == model.modelUri }) {
            dependencies[index] = dependency
        } else {
            dependencies.append(dependency)
        }
        modifiedAt = Date()
        return dependency
    }

    /// Remove a dependency. Refused (returns the number of uses) while nodes
    /// of the project still use its namespace; the unused namespace entry is
    /// dropped when it is the last one in the table.
    @discardableResult
    func removeDependency(_ dependency: NodeSetProjectDependency) -> Int {
        guard let index = namespaceUris.firstIndex(of: dependency.modelUri) else {
            dependencies.removeAll { $0.modelUri == dependency.modelUri }
            requiredModels.removeAll { $0.modelUri == dependency.modelUri }
            return 0
        }
        let usage = toEditableNodeSet(embeddingModel: false).namespaceUsageCount(index)
        guard usage == 0 else { return usage }
        dependencies.removeAll { $0.modelUri == dependency.modelUri }
        requiredModels.removeAll { $0.modelUri == dependency.modelUri }
        if index == namespaceUris.count - 1 && index != modelNamespaceIndex && index > 0 {
            namespaceUris.removeLast()
        }
        modifiedAt = Date()
        return 0
    }

    /// Catalog entries of all loaded dependencies.
    var catalog: [NodeSetProjectDependency.CatalogEntry] {
        dependencies.flatMap(\.catalog)
    }
}

// Snapshot / restore / undo

extension NodeSetProject {

    /// Value copy of the whole project.
    func snapshot() -> NodeSetProjectSnapshot {
        NodeSetProjectSnapshot(
            version: version,
            publicationDate: publicationDate,
            createdAt: createdAt,
            namespaceUris: namespaceUris,
            modelNamespaceIndex: modelNamespaceIndex,
            aliases: aliases.map { AliasSnapshot(id: $0.id, name: $0.name, nodeId: $0.nodeId) },
            requiredModels: requiredModels.map {
                RequiredModelSnapshot(id: $0.id, modelUri: $0.modelUri, version: $0.version,
                                      publicationDate: $0.publicationDate, extraAttributes: $0.extraAttributes)
            },
            additionalModels: additionalModels,
            modelExtraAttributes: modelExtraAttributes,
            extensionsXml: extensionsXml,
            objectTypes: objectTypes.map { $0.snapshot() },
            variableTypes: variableTypes.map { $0.snapshot() },
            referenceTypes: referenceTypes.map { $0.snapshot() },
            dataTypes: dataTypes.map { $0.snapshot() },
            methods: methods.map { $0.snapshot() },
            objects: objects.map { $0.snapshot() },
            variables: variables.map { $0.snapshot() },
            model: modelSnapshot()
        )
    }

    /// Name, modeled elements and dependencies.
    func modelSnapshot() -> NodeSetProjectModel {
        NodeSetProjectModel(
            name: name,
            structures: structures.map(\.snapshot),
            enumerations: enumerations.map(\.snapshot),
            optionSets: optionSets.map(\.snapshot),
            eventTypes: eventTypes.map(\.snapshot),
            alarmTypes: alarmTypes.map(\.snapshot),
            stateMachines: stateMachines.map(\.snapshot),
            programs: programs.map(\.snapshot),
            interfaces: interfaces.map(\.snapshot),
            dependencies: dependencies)
    }

    /// Restore a snapshot; objects are reused by id, so open editors and
    /// selections keep their objects, and unchanged ones are not touched.
    func restore(_ s: NodeSetProjectSnapshot) {
        if version != s.version { version = s.version }
        if publicationDate != s.publicationDate { publicationDate = s.publicationDate }
        createdAt = s.createdAt
        if namespaceUris != s.namespaceUris { namespaceUris = s.namespaceUris }
        if modelNamespaceIndex != s.modelNamespaceIndex { modelNamespaceIndex = s.modelNamespaceIndex }
        if aliases.map({ AliasSnapshot(id: $0.id, name: $0.name, nodeId: $0.nodeId) }) != s.aliases {
            aliases = s.aliases.map { EditableAlias(id: $0.id, name: $0.name, nodeId: $0.nodeId) }
        }
        let required = requiredModels.map {
            RequiredModelSnapshot(id: $0.id, modelUri: $0.modelUri, version: $0.version,
                                  publicationDate: $0.publicationDate, extraAttributes: $0.extraAttributes)
        }
        if required != s.requiredModels {
            requiredModels = s.requiredModels.map {
                EditableRequiredModel(id: $0.id, modelUri: $0.modelUri, version: $0.version,
                                      publicationDate: $0.publicationDate, extraAttributes: $0.extraAttributes)
            }
        }
        if additionalModels != s.additionalModels { additionalModels = s.additionalModels }
        if modelExtraAttributes != s.modelExtraAttributes { modelExtraAttributes = s.modelExtraAttributes }
        if extensionsXml != s.extensionsXml { extensionsXml = s.extensionsXml }

        var instances: [UUID: EditableNode] = [:]
        for node in allGenericNodes { instances[node.id] = node }
        func nodes(_ states: [NodeSnapshot], current: [EditableNode]) -> [EditableNode]? {
            let restored = states.map { state -> EditableNode in
                let node = instances[state.id] ?? EditableNode(id: state.id)
                if node.snapshot() != state { node.apply(state) }
                return node
            }
            let unchanged = restored.count == current.count && zip(restored, current).allSatisfy { $0 === $1 }
            return unchanged ? nil : restored
        }
        if let list = nodes(s.objectTypes, current: objectTypes) { objectTypes = list }
        if let list = nodes(s.variableTypes, current: variableTypes) { variableTypes = list }
        if let list = nodes(s.referenceTypes, current: referenceTypes) { referenceTypes = list }
        if let list = nodes(s.dataTypes, current: dataTypes) { dataTypes = list }
        if let list = nodes(s.methods, current: methods) { methods = list }
        if let list = nodes(s.objects, current: objects) { objects = list }
        if let list = nodes(s.variables, current: variables) { variables = list }

        restoreModel(s.model)
        modifiedAt = Date()
    }

    /// Set name, modeled elements and dependencies from `model`.
    func restoreModel(_ model: NodeSetProjectModel) {
        if name != model.name { name = model.name }
        func list<Object: AnyObject & Identifiable, State: Identifiable & Equatable>(
            _ states: [State], _ current: [Object], snapshot: (Object) -> State,
            make: (State) -> Object, apply: (Object, State) -> Void
        ) -> [Object]? where Object.ID == UUID, State.ID == UUID {
            guard current.map(snapshot) != states else { return nil }
            return NodeSetProjectRestore.reuse(states, from: current, make: make, apply: apply)
        }
        if let restored = list(model.structures, structures, snapshot: \.snapshot,
                               make: { EditableStructuredDataType(id: $0.id) }, apply: { $0.apply($1) }) {
            structures = restored
        }
        if let restored = list(model.enumerations, enumerations, snapshot: \.snapshot,
                               make: { EditableEnumeration(id: $0.id) }, apply: { $0.apply($1) }) {
            enumerations = restored
        }
        if let restored = list(model.optionSets, optionSets, snapshot: \.snapshot,
                               make: { EditableEnumeration(id: $0.id, isOptionSet: true) }, apply: { $0.apply($1) }) {
            optionSets = restored
        }
        if let restored = list(model.eventTypes, eventTypes, snapshot: \.snapshot,
                               make: { EditableEventType(id: $0.id) }, apply: { $0.apply($1) }) {
            eventTypes = restored
        }
        if let restored = list(model.alarmTypes, alarmTypes, snapshot: \.snapshot,
                               make: { EditableAlarmType(id: $0.id) }, apply: { $0.apply($1) }) {
            alarmTypes = restored
        }
        if let restored = list(model.stateMachines, stateMachines, snapshot: \.snapshot,
                               make: { EditableStateMachine(id: $0.id) }, apply: { $0.apply($1) }) {
            stateMachines = restored
        }
        if let restored = list(model.programs, programs, snapshot: \.snapshot,
                               make: { EditableProgram(id: $0.id) }, apply: { $0.apply($1) }) {
            programs = restored
        }
        if let restored = list(model.interfaces, interfaces, snapshot: \.snapshot,
                               make: { EditableInterface(id: $0.id) }, apply: { $0.apply($1) }) {
            interfaces = restored
        }
        if dependencies != model.dependencies {
            // Catalogs are not part of saved files: keep loaded ones.
            let loaded = Dictionary(dependencies.map { ($0.modelUri, $0.catalog) }, uniquingKeysWith: { first, _ in first })
            dependencies = model.dependencies.map { dependency in
                var dependency = dependency
                if dependency.catalog.isEmpty, let catalog = loaded[dependency.modelUri] { dependency.catalog = catalog }
                return dependency
            }
        }
    }

    /// `current` with the difference `from` → `to` applied (see
    /// `EditableNodeSet.applyingDelta`): metadata and elements the step
    /// changed take the `to` value; everything else stays as in `current`.
    static func applyingDelta(from: NodeSetProjectSnapshot, to: NodeSetProjectSnapshot,
                              onto current: NodeSetProjectSnapshot) -> NodeSetProjectSnapshot {
        var result = current
        func take<V: Equatable>(_ keyPath: WritableKeyPath<NodeSetProjectSnapshot, V>) {
            if from[keyPath: keyPath] != to[keyPath: keyPath] { result[keyPath: keyPath] = to[keyPath: keyPath] }
        }
        take(\.version); take(\.publicationDate); take(\.createdAt); take(\.namespaceUris)
        take(\.modelNamespaceIndex); take(\.aliases); take(\.requiredModels); take(\.additionalModels)
        take(\.modelExtraAttributes); take(\.extensionsXml); take(\.model.name)

        func nodes(_ keyPath: WritableKeyPath<NodeSetProjectSnapshot, [NodeSnapshot]>) {
            result[keyPath: keyPath] = NodeSetUndoDelta.apply(
                from: from[keyPath: keyPath], to: to[keyPath: keyPath], onto: current[keyPath: keyPath],
                merge: EditableNodeSet.mergingNodeDelta)
        }
        nodes(\.objectTypes); nodes(\.variableTypes); nodes(\.referenceTypes); nodes(\.dataTypes)
        nodes(\.methods); nodes(\.objects); nodes(\.variables)

        func elements<Element: Identifiable & Equatable>(_ keyPath: WritableKeyPath<NodeSetProjectSnapshot, [Element]>)
            where Element.ID: Hashable {
            result[keyPath: keyPath] = NodeSetUndoDelta.apply(
                from: from[keyPath: keyPath], to: to[keyPath: keyPath], onto: current[keyPath: keyPath])
        }
        elements(\.model.structures); elements(\.model.enumerations); elements(\.model.optionSets)
        elements(\.model.eventTypes); elements(\.model.alarmTypes); elements(\.model.stateMachines)
        elements(\.model.programs); elements(\.model.interfaces); elements(\.model.dependencies)
        return result
    }

    /// `from` / `to` reduced to their difference: equal metadata blanked,
    /// element lists compacted (`NodeSetUndoDelta.compacted`). `applyingDelta`
    /// gives the same result for the reduced pair.
    static func compactedDelta(from: NodeSetProjectSnapshot, to: NodeSetProjectSnapshot)
        -> (from: NodeSetProjectSnapshot, to: NodeSetProjectSnapshot) {
        var a = from, b = to
        func blankIfEqual<V: Equatable>(_ keyPath: WritableKeyPath<NodeSetProjectSnapshot, V>, _ empty: V) {
            if a[keyPath: keyPath] == b[keyPath: keyPath] {
                a[keyPath: keyPath] = empty
                b[keyPath: keyPath] = empty
            }
        }
        blankIfEqual(\.namespaceUris, []); blankIfEqual(\.aliases, []); blankIfEqual(\.requiredModels, [])
        blankIfEqual(\.additionalModels, []); blankIfEqual(\.modelExtraAttributes, [])
        blankIfEqual(\.extensionsXml, nil)
        // Not part of the delta (written on export only).
        a.model.exportedNodes = [:]
        b.model.exportedNodes = [:]

        func compact<Element: Identifiable & Equatable>(_ keyPath: WritableKeyPath<NodeSetProjectSnapshot, [Element]>)
            where Element.ID: Hashable {
            let reduced = NodeSetUndoDelta.compacted(from: a[keyPath: keyPath], to: b[keyPath: keyPath])
            a[keyPath: keyPath] = reduced.from
            b[keyPath: keyPath] = reduced.to
        }
        compact(\.objectTypes); compact(\.variableTypes); compact(\.referenceTypes); compact(\.dataTypes)
        compact(\.methods); compact(\.objects); compact(\.variables)
        compact(\.model.structures); compact(\.model.enumerations); compact(\.model.optionSets)
        compact(\.model.eventTypes); compact(\.model.alarmTypes); compact(\.model.stateMachines)
        compact(\.model.programs); compact(\.model.interfaces); compact(\.model.dependencies)
        return (a, b)
    }

    /// One undo step. Only the difference is kept, so a long session does
    /// not hold a copy of the whole project (and its catalogs) per step.
    private struct UndoStep {
        let before: NodeSetProjectSnapshot
        let after: NodeSetProjectSnapshot

        init(before: NodeSetProjectSnapshot, after: NodeSetProjectSnapshot) {
            (self.before, self.after) = NodeSetProject.compactedDelta(from: before, to: after)
        }
    }

    /// Run `change` as one undoable step (plain call without undo manager).
    @discardableResult
    func performUndoable<Result>(_ actionName: String, undoManager: UndoManager?,
                                 afterRestore: (@MainActor () -> Void)? = nil,
                                 _ change: () throws -> Result) rethrows -> Result {
        guard let undoManager else { return try change() }
        let before = snapshot()
        let result = try change()
        registerUndoStep(from: before, actionName: actionName, undoManager: undoManager, afterRestore: afterRestore)
        return result
    }

    /// Register the change `before` → current state (`after` when the caller
    /// has taken it already) as one undo step. Returns the current state.
    @discardableResult
    func registerUndoStep(from before: NodeSetProjectSnapshot, after current: NodeSetProjectSnapshot? = nil,
                          actionName: String, undoManager: UndoManager,
                          afterRestore: (@MainActor () -> Void)? = nil) -> NodeSetProjectSnapshot {
        let after = current ?? snapshot()
        guard after != before else { return after }
        registerStep(UndoStep(before: before, after: after), reverting: true, undoManager: undoManager,
                     actionName: actionName, afterRestore: afterRestore)
        return after
    }

    private func registerStep(_ step: UndoStep, reverting: Bool, undoManager: UndoManager,
                              actionName: String, afterRestore: (@MainActor () -> Void)?) {
        undoManager.registerUndo(withTarget: self) { project in
            let (from, to) = reverting ? (step.after, step.before) : (step.before, step.after)
            project.restore(Self.applyingDelta(from: from, to: to, onto: project.snapshot()))
            project.registerStep(step, reverting: !reverting, undoManager: undoManager,
                                 actionName: actionName, afterRestore: afterRestore)
            afterRestore?()
        }
        undoManager.setActionName(actionName)
    }
}
