//
//  NodeSetSnapshot.swift
//  OPC_player
//
//  Sendable value copies of an EditableNodeSet. Export and C++ generation
//  run on a snapshot off the main actor (no half-edited state can leak into
//  a file), and undo/redo restores a snapshot.
//  Author: Lucas Abdulwahed
//

import Foundation

// Shared value types

/// A LocalizedText entry beyond the first (DisplayName / Description).
nonisolated struct NodeSetLocalizedEntry: Sendable, Hashable {
    var locale: String
    var text: String
}

/// A node attribute the editor does not model (AccessLevelEx, AccessRestrictions,
/// Executable, …); written back unchanged.
nonisolated struct NodeSetXMLAttribute: Sendable, Hashable {
    var name: String
    var value: String
}

/// A node child element the editor does not model (Category, Documentation,
/// RolePermissions, Extensions, …) as serialized XML, keyed by its local name.
nonisolated struct NodeSetRawElement: Sendable, Hashable {
    var name: String
    var xml: String
}

/// The modeled value at import time; the imported `<Value>` XML is written
/// back verbatim as long as these fields are unchanged.
nonisolated struct NodeSetRawValueBasis: Sendable, Hashable {
    var value: String
    var dataType: String
    var valueRank: Int
    var valueIsArray: Bool
}

/// The modeled definition at import time (see `NodeSetRawValueBasis`).
nonisolated struct NodeSetRawDefinitionBasis: Sendable, Hashable {
    var structureFields: [StructureField]
    var enumValues: [EnumValueEntry]
    var isUnion: Bool
    var isOptionSet: Bool
}

nonisolated struct NodeSetRequiredModelInfo: Sendable, Hashable {
    var modelUri: String
    var version: String?
    var publicationDate: String?
    /// Attributes without a dedicated field (XmlSchemaUri, …), written back unchanged.
    var extraAttributes: [NodeSetXMLAttribute] = []
}

/// A further `<Model>` entry of an imported NodeSet (files may describe more
/// than one model); kept so the export does not drop it.
nonisolated struct NodeSetModelInfo: Sendable, Hashable {
    var modelUri: String
    var version: String?
    var publicationDate: String?
    var requiredModels: [NodeSetRequiredModelInfo]
    /// Attributes without a dedicated field (XmlSchemaUri, ModelVersion, …).
    var extraAttributes: [NodeSetXMLAttribute] = []
}

// Snapshot

nonisolated struct NodeSetSnapshot: Sendable, Equatable {
    var name: String
    var modelNamespaceIndex: Int
    var version: String
    var publicationDate: Date
    var namespaces: [NamespaceSnapshot]
    var aliases: [AliasSnapshot]
    var requiredModels: [RequiredModelSnapshot]
    /// Attributes of the main `<Model>` without a dedicated field (XmlSchemaUri, …).
    var modelExtraAttributes: [NodeSetXMLAttribute]
    var additionalModels: [NodeSetModelInfo]
    var extensionsXml: String?
    var nodes: [NodeSnapshot]
    var createdAt: Date
    var modifiedAt: Date

    /// Namespace table sorted by index.
    var namespaceTable: [NamespaceSnapshot] { namespaces.sorted { $0.index < $1.index } }

    /// The model URI (namespace table entry of the model namespace).
    var namespaceUri: String {
        namespaces.first { $0.index == modelNamespaceIndex }?.uri ?? ""
    }

    /// Alias name → NodeId (first definition wins).
    var aliasMap: [String: String] {
        NodeSetStandardIds.aliasMap(aliases.map { ($0.name, $0.nodeId) })
    }
}

nonisolated struct NamespaceSnapshot: Sendable, Hashable {
    var id: UUID
    var index: Int
    var uri: String
}

nonisolated struct AliasSnapshot: Sendable, Hashable {
    var id: UUID
    var name: String
    var nodeId: String
}

nonisolated struct RequiredModelSnapshot: Sendable, Hashable {
    var id: UUID
    var modelUri: String
    var version: String?
    var publicationDate: String?
    var extraAttributes: [NodeSetXMLAttribute]
}

nonisolated struct ReferenceSnapshot: Sendable, Hashable {
    var id: UUID
    var referenceType: String
    var isForward: Bool
    var targetNodeId: String

    init(id: UUID = UUID(), referenceType: String, isForward: Bool, targetNodeId: String) {
        self.id = id
        self.referenceType = referenceType
        self.isForward = isForward
        self.targetNodeId = targetNodeId
    }
}

nonisolated struct ArgumentSnapshot: Sendable, Hashable {
    var id: UUID
    var name: String
    var dataType: String
    var valueRank: Int
    var arrayDimensions: String
    var description: String
}

/// All state of one EditableNode. Field names match EditableNode, so code
/// written against either type reads the same.
nonisolated struct NodeSnapshot: Sendable, Hashable, Identifiable {
    var id: UUID
    var nodeId: String
    var browseName: String
    var displayName: String
    var nodeDescription: String
    var nodeClass: EditableNodeClass
    var parentNodeId: String
    var dataType: String
    var value: String
    var valueIsArray: Bool
    var accessLevel: UInt8
    var userAccessLevel: UInt8
    var valueRank: Int
    var arrayDimensions: String
    var isAbstract: Bool
    var symmetric: Bool
    var inverseName: String
    var references: [ReferenceSnapshot]
    var writeMask: UInt32
    var userWriteMask: UInt32
    var eventNotifier: UInt8
    var historizing: Bool
    var minimumSamplingInterval: Double
    var inputArguments: [ArgumentSnapshot]
    var outputArguments: [ArgumentSnapshot]
    var modellingRule: NodeSetModellingRule?
    var structureFields: [StructureField]
    var isUnion: Bool
    var enumValues: [EnumValueEntry]
    var isOptionSet: Bool
    var displayNameLocale: String
    var descriptionLocale: String
    var additionalDisplayNames: [NodeSetLocalizedEntry]
    var additionalDescriptions: [NodeSetLocalizedEntry]
    var symbolicName: String
    var releaseStatus: String
    var methodDeclarationId: String
    var extraAttributes: [NodeSetXMLAttribute]
    var rawElements: [NodeSetRawElement]
    var rawValueXml: String?
    var rawValueBasis: NodeSetRawValueBasis?
    var rawDefinitionXml: String?
    var rawDefinitionBasis: NodeSetRawDefinitionBasis?

    /// The imported `<Value>` XML while the modeled value is unchanged.
    var passthroughValueXml: String? {
        guard let rawValueXml, let rawValueBasis,
              rawValueBasis == NodeSetRawValueBasis(value: value, dataType: dataType,
                                                    valueRank: valueRank, valueIsArray: valueIsArray)
        else { return nil }
        return rawValueXml
    }

    /// The imported `<Definition>` XML while the modeled definition is unchanged.
    var passthroughDefinitionXml: String? {
        guard let rawDefinitionXml, let rawDefinitionBasis,
              rawDefinitionBasis == NodeSetRawDefinitionBasis(structureFields: structureFields,
                                                              enumValues: enumValues,
                                                              isUnion: isUnion, isOptionSet: isOptionSet)
        else { return nil }
        return rawDefinitionXml
    }
}

// Snapshot / restore

extension EditableNodeSet {

    /// Value copy of the whole set (cheap enough to take per edit or export).
    func snapshot() -> NodeSetSnapshot {
        NodeSetSnapshot(
            name: name,
            modelNamespaceIndex: modelNamespaceIndex,
            version: version,
            publicationDate: publicationDate,
            namespaces: namespaceUris.map { NamespaceSnapshot(id: $0.id, index: $0.index, uri: $0.uri) },
            aliases: aliases.map { AliasSnapshot(id: $0.id, name: $0.name, nodeId: $0.nodeId) },
            requiredModels: requiredModels.map {
                RequiredModelSnapshot(id: $0.id, modelUri: $0.modelUri, version: $0.version,
                                      publicationDate: $0.publicationDate, extraAttributes: $0.extraAttributes)
            },
            modelExtraAttributes: modelExtraAttributes,
            additionalModels: additionalModels,
            extensionsXml: extensionsXml,
            nodes: nodes.map { $0.snapshot() },
            createdAt: createdAt,
            modifiedAt: modifiedAt
        )
    }

    /// Restore a snapshot. Node instances are reused by id (from the current
    /// nodes and `pool`), so selections keep pointing at the same objects;
    /// unchanged nodes are not touched (no needless observation updates).
    func restore(_ snapshot: NodeSetSnapshot, reusing pool: [EditableNode] = []) {
        var instances: [UUID: EditableNode] = [:]
        for node in pool + nodes { instances[node.id] = node }

        name = snapshot.name
        version = snapshot.version
        publicationDate = snapshot.publicationDate
        if namespaceUris.map({ NamespaceSnapshot(id: $0.id, index: $0.index, uri: $0.uri) }) != snapshot.namespaces {
            namespaceUris = snapshot.namespaces.map { EditableNamespace(id: $0.id, index: $0.index, uri: $0.uri) }
        }
        modelNamespaceIndex = snapshot.modelNamespaceIndex
        if aliases.map({ AliasSnapshot(id: $0.id, name: $0.name, nodeId: $0.nodeId) }) != snapshot.aliases {
            aliases = snapshot.aliases.map { EditableAlias(id: $0.id, name: $0.name, nodeId: $0.nodeId) }
        }
        requiredModels = snapshot.requiredModels.map {
            EditableRequiredModel(id: $0.id, modelUri: $0.modelUri, version: $0.version,
                                  publicationDate: $0.publicationDate, extraAttributes: $0.extraAttributes)
        }
        modelExtraAttributes = snapshot.modelExtraAttributes
        additionalModels = snapshot.additionalModels
        extensionsXml = snapshot.extensionsXml

        let restored = snapshot.nodes.map { state -> EditableNode in
            let node = instances[state.id] ?? EditableNode(id: state.id)
            if node.snapshot() != state { node.apply(state) }
            return node
        }
        if restored.map(\.id) != nodes.map(\.id) || zip(restored, nodes).contains(where: { $0 !== $1 }) {
            nodes = restored
        }
        createdAt = snapshot.createdAt
        modifiedAt = Date()
    }
}

extension EditableNode {

    func snapshot() -> NodeSnapshot {
        NodeSnapshot(
            id: id, nodeId: nodeId, browseName: browseName, displayName: displayName,
            nodeDescription: nodeDescription, nodeClass: nodeClass, parentNodeId: parentNodeId,
            dataType: dataType, value: value, valueIsArray: valueIsArray, accessLevel: accessLevel,
            userAccessLevel: userAccessLevel, valueRank: valueRank, arrayDimensions: arrayDimensions,
            isAbstract: isAbstract, symmetric: symmetric, inverseName: inverseName,
            references: references.map {
                ReferenceSnapshot(id: $0.id, referenceType: $0.referenceType, isForward: $0.isForward,
                                  targetNodeId: $0.targetNodeId)
            },
            writeMask: writeMask, userWriteMask: userWriteMask, eventNotifier: eventNotifier,
            historizing: historizing, minimumSamplingInterval: minimumSamplingInterval,
            inputArguments: inputArguments.map(\.snapshot),
            outputArguments: outputArguments.map(\.snapshot),
            modellingRule: modellingRule, structureFields: structureFields, isUnion: isUnion,
            enumValues: enumValues, isOptionSet: isOptionSet, displayNameLocale: displayNameLocale,
            descriptionLocale: descriptionLocale, additionalDisplayNames: additionalDisplayNames,
            additionalDescriptions: additionalDescriptions, symbolicName: symbolicName,
            releaseStatus: releaseStatus, methodDeclarationId: methodDeclarationId,
            extraAttributes: extraAttributes, rawElements: rawElements, rawValueXml: rawValueXml,
            rawValueBasis: rawValueBasis, rawDefinitionXml: rawDefinitionXml,
            rawDefinitionBasis: rawDefinitionBasis
        )
    }

    /// Overwrite all state except the identity (`id`).
    func apply(_ s: NodeSnapshot) {
        nodeId = s.nodeId
        browseName = s.browseName
        displayName = s.displayName
        nodeDescription = s.nodeDescription
        nodeClass = s.nodeClass
        parentNodeId = s.parentNodeId
        dataType = s.dataType
        value = s.value
        valueIsArray = s.valueIsArray
        accessLevel = s.accessLevel
        userAccessLevel = s.userAccessLevel
        valueRank = s.valueRank
        arrayDimensions = s.arrayDimensions
        isAbstract = s.isAbstract
        symmetric = s.symmetric
        inverseName = s.inverseName
        references = s.references.map {
            EditableReference(id: $0.id, referenceType: $0.referenceType, isForward: $0.isForward,
                              targetNodeId: $0.targetNodeId)
        }
        writeMask = s.writeMask
        userWriteMask = s.userWriteMask
        eventNotifier = s.eventNotifier
        historizing = s.historizing
        minimumSamplingInterval = s.minimumSamplingInterval
        inputArguments = s.inputArguments.map(EditableArgument.init(snapshot:))
        outputArguments = s.outputArguments.map(EditableArgument.init(snapshot:))
        modellingRule = s.modellingRule
        structureFields = s.structureFields
        isUnion = s.isUnion
        enumValues = s.enumValues
        isOptionSet = s.isOptionSet
        displayNameLocale = s.displayNameLocale
        descriptionLocale = s.descriptionLocale
        additionalDisplayNames = s.additionalDisplayNames
        additionalDescriptions = s.additionalDescriptions
        symbolicName = s.symbolicName
        releaseStatus = s.releaseStatus
        methodDeclarationId = s.methodDeclarationId
        extraAttributes = s.extraAttributes
        rawElements = s.rawElements
        rawValueXml = s.rawValueXml
        rawValueBasis = s.rawValueBasis
        rawDefinitionXml = s.rawDefinitionXml
        rawDefinitionBasis = s.rawDefinitionBasis
    }
}

extension EditableArgument {
    var snapshot: ArgumentSnapshot {
        ArgumentSnapshot(id: id, name: name, dataType: dataType, valueRank: valueRank,
                         arrayDimensions: arrayDimensions, description: description)
    }

    convenience init(snapshot s: ArgumentSnapshot) {
        self.init(id: s.id, name: s.name, dataType: s.dataType, valueRank: s.valueRank,
                  description: s.description)
        arrayDimensions = s.arrayDimensions
    }
}

// Undo / redo

extension EditableNodeSet {

    /// One undoable step: the states before and after the change, plus the
    /// node instances involved, so an undone deletion brings back the very
    /// same objects. Only the difference is kept (`applyingDelta` needs no
    /// more), so a long session does not hold a copy of the set per step.
    private struct UndoStep {
        let before: NodeSetSnapshot
        let after: NodeSetSnapshot
        let instances: [EditableNode]

        init(before: NodeSetSnapshot, after: NodeSetSnapshot, instances: [EditableNode]) {
            var a = before, b = after
            func blankIfEqual<V: Equatable>(_ keyPath: WritableKeyPath<NodeSetSnapshot, V>, _ empty: V) {
                if a[keyPath: keyPath] == b[keyPath: keyPath] {
                    a[keyPath: keyPath] = empty
                    b[keyPath: keyPath] = empty
                }
            }
            blankIfEqual(\.namespaces, []); blankIfEqual(\.aliases, []); blankIfEqual(\.requiredModels, [])
            blankIfEqual(\.modelExtraAttributes, []); blankIfEqual(\.additionalModels, [])
            blankIfEqual(\.extensionsXml, nil)
            let nodes = NodeSetUndoDelta.compacted(from: before.nodes, to: after.nodes)
            a.nodes = nodes.from
            b.nodes = nodes.to
            self.before = a
            self.after = b
            // Restoring only touches nodes of the reduced lists.
            let involved = Set(nodes.from.map(\.id)).union(nodes.to.map(\.id))
            self.instances = instances.filter { involved.contains($0.id) }
        }
    }

    /// Run `change` as one undoable step on `undoManager` (no-op wrapper when
    /// nil). Undo reverts only what the change itself did (nodes, fields and
    /// set properties it modified); edits made afterwards that are not undo
    /// steps themselves are kept. `afterRestore` runs after undo and redo
    /// (e.g. to mark the document dirty or to drop a stale selection).
    @discardableResult
    func performUndoable<Result>(_ actionName: String,
                                 undoManager: UndoManager?,
                                 afterRestore: (@MainActor () -> Void)? = nil,
                                 _ change: () throws -> Result) rethrows -> Result {
        guard let undoManager else { return try change() }
        let before = snapshot()
        let beforeInstances = nodes
        let result = try change()
        let after = snapshot()
        // A refused change (e.g. a protected namespace) is no undo step.
        guard after != before else { return result }
        let step = UndoStep(before: before, after: after, instances: beforeInstances + nodes)
        registerStep(step, reverting: true, undoManager: undoManager, actionName: actionName,
                     afterRestore: afterRestore)
        return result
    }

    /// Register a change that already happened (`before` → current state) as
    /// one undo step, e.g. field edits collected since the last checkpoint.
    /// `instances` are node objects that existed in `before`.
    func registerUndoStep(from before: NodeSetSnapshot, instances: [EditableNode] = [],
                          actionName: String, undoManager: UndoManager,
                          afterRestore: (@MainActor () -> Void)? = nil) {
        let after = snapshot()
        guard after.nodes != before.nodes || Self.metadataDiffers(before, after) else { return }
        let step = UndoStep(before: before, after: after, instances: instances + nodes)
        registerStep(step, reverting: true, undoManager: undoManager, actionName: actionName,
                     afterRestore: afterRestore)
    }

    private static func metadataDiffers(_ lhs: NodeSetSnapshot, _ rhs: NodeSetSnapshot) -> Bool {
        var a = lhs, b = rhs
        a.nodes = []; b.nodes = []
        a.modifiedAt = .distantPast; b.modifiedAt = .distantPast
        return a != b
    }

    private func registerStep(_ step: UndoStep, reverting: Bool, undoManager: UndoManager,
                              actionName: String, afterRestore: (@MainActor () -> Void)?) {
        undoManager.registerUndo(withTarget: self) { set in
            let (from, to) = reverting ? (step.after, step.before) : (step.before, step.after)
            set.restore(Self.applyingDelta(from: from, to: to, onto: set.snapshot()),
                        reusing: step.instances + set.nodes)
            // Registering the inverse while undoing makes it the redo action.
            set.registerStep(step, reverting: !reverting, undoManager: undoManager,
                             actionName: actionName, afterRestore: afterRestore)
            afterRestore?()
        }
        undoManager.setActionName(actionName)
    }

    /// `current` with the difference `from` → `to` applied: set properties and
    /// node fields that differ between `from` and `to` take the `to` value,
    /// nodes only in `from` are removed, nodes only in `to` are re-inserted
    /// (after their predecessor in `to`). Everything else stays as in `current`.
    static func applyingDelta(from: NodeSetSnapshot, to: NodeSetSnapshot,
                              onto current: NodeSetSnapshot) -> NodeSetSnapshot {
        var result = current
        func take<V: Equatable>(_ keyPath: WritableKeyPath<NodeSetSnapshot, V>) {
            if from[keyPath: keyPath] != to[keyPath: keyPath] { result[keyPath: keyPath] = to[keyPath: keyPath] }
        }
        take(\.name)
        take(\.modelNamespaceIndex)
        take(\.version)
        take(\.publicationDate)
        take(\.namespaces)
        take(\.aliases)
        take(\.requiredModels)
        take(\.modelExtraAttributes)
        take(\.additionalModels)
        take(\.extensionsXml)
        take(\.createdAt)

        result.nodes = NodeSetUndoDelta.apply(from: from.nodes, to: to.nodes, onto: current.nodes,
                                              merge: mergingNodeDelta)
        return result
    }

    /// Field-wise: only the fields the step changed are set on `current`.
    static func mergingNodeDelta(from: NodeSnapshot, to: NodeSnapshot,
                                         onto current: NodeSnapshot) -> NodeSnapshot {
        var result = current
        func take<V: Equatable>(_ keyPath: WritableKeyPath<NodeSnapshot, V>) {
            if from[keyPath: keyPath] != to[keyPath: keyPath] { result[keyPath: keyPath] = to[keyPath: keyPath] }
        }
        take(\.nodeId); take(\.browseName); take(\.displayName); take(\.nodeDescription)
        take(\.nodeClass); take(\.parentNodeId); take(\.dataType); take(\.value); take(\.valueIsArray)
        take(\.accessLevel); take(\.userAccessLevel); take(\.valueRank); take(\.arrayDimensions)
        take(\.isAbstract); take(\.symmetric); take(\.inverseName); take(\.references)
        take(\.writeMask); take(\.userWriteMask); take(\.eventNotifier); take(\.historizing)
        take(\.minimumSamplingInterval); take(\.inputArguments); take(\.outputArguments)
        take(\.modellingRule); take(\.structureFields); take(\.isUnion); take(\.enumValues)
        take(\.isOptionSet); take(\.displayNameLocale); take(\.descriptionLocale)
        take(\.additionalDisplayNames); take(\.additionalDescriptions); take(\.symbolicName)
        take(\.releaseStatus); take(\.methodDeclarationId); take(\.extraAttributes)
        take(\.rawElements); take(\.rawValueXml); take(\.rawValueBasis)
        take(\.rawDefinitionXml); take(\.rawDefinitionBasis)
        return result
    }
}

// Delta of identified elements

nonisolated enum NodeSetUndoDelta {

    /// `from` / `to` reduced to what `apply` needs: removed, inserted and
    /// changed elements, plus the unchanged predecessor of each removed or
    /// inserted one (its position on re-insertion). An undo step then stores
    /// the edit instead of the whole model. Only difference to the full
    /// lists: when that predecessor no longer exists on re-insertion, the
    /// element goes to the start instead of after an earlier neighbour.
    static func compacted<Element: Identifiable & Equatable>(
        from: [Element], to: [Element]
    ) -> (from: [Element], to: [Element]) where Element.ID: Hashable {
        guard from != to else { return ([], []) }
        let fromById = Dictionary(from.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let toById = Dictionary(to.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Duplicate ids: `apply` matches by first occurrence, keep everything.
        guard fromById.count == from.count, toById.count == to.count else { return (from, to) }
        var keep = Set<Element.ID>()
        func mark(_ list: [Element], counterparts: [Element.ID: Element]) {
            for (index, element) in list.enumerated() {
                if let counterpart = counterparts[element.id] {
                    if counterpart != element { keep.insert(element.id) }
                } else {
                    keep.insert(element.id)
                    if index > 0 { keep.insert(list[index - 1].id) }
                }
            }
        }
        mark(from, counterparts: toById)
        mark(to, counterparts: fromById)
        return (from.filter { keep.contains($0.id) }, to.filter { keep.contains($0.id) })
    }

    /// `current` with the difference `from` → `to` applied element-wise:
    /// elements only in `from` are removed, elements only in `to` are
    /// inserted after their predecessor in `to`, changed elements are merged
    /// with `merge(old, new, current)`; everything else stays as in `current`.
    static func apply<Element: Identifiable & Equatable>(
        from: [Element], to: [Element], onto current: [Element],
        merge: (Element, Element, Element) -> Element = { _, new, _ in new }
    ) -> [Element] where Element.ID: Hashable {
        guard from != to else { return current }
        let fromById = Dictionary(from.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let toById = Dictionary(to.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [Element] = current.compactMap { element in
            guard let old = fromById[element.id] else { return element }
            guard let new = toById[element.id] else { return nil }
            return old == new ? element : merge(old, new, element)
        }
        var present = Set(result.map(\.id))
        for (index, element) in to.enumerated() where fromById[element.id] == nil && !present.contains(element.id) {
            let predecessor = to[..<index].last { present.contains($0.id) }
            let position = predecessor.flatMap { p in result.firstIndex { $0.id == p.id } }.map { $0 + 1 } ?? 0
            result.insert(element, at: position)
            present.insert(element.id)
        }
        return result
    }
}

// Undo history limit

extension UndoManager {
    /// Undo steps of the NodeSet editors hold model states; the history of
    /// a long modeling session is capped (oldest steps are dropped).
    static let nodeSetUndoLevels = 200

    func limitNodeSetUndoLevels() {
        if levelsOfUndo == 0 || levelsOfUndo > Self.nodeSetUndoLevels { levelsOfUndo = Self.nodeSetUndoLevels }
    }
}
