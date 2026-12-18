//
//  NodeSetEditorViewModel.swift
//  OPC_player
//
//  ViewModel for NodeSet Editor functionality
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//
//  Each open NodeSet is a document with its own saved state and file:
//  closing or quitting asks before unsaved changes are lost, ⌘S writes to
//  the file it was last saved to. Every edit is undoable (structural edits
//  as named steps, field edits as one step per burst of edits).
//

import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class NodeSetEditorViewModel {
    // State

    var nodeSets: [EditableNodeSet] = []
    var selectedNodeSet: EditableNodeSet?
    var selectedNode: EditableNode?
    var selectedReference: EditableReference?

    var isLoading = false
    var errorMessage: String?
    var showError = false
    /// Non-fatal problems of the last import (values that could not be represented).
    var importWarnings: [String] = []

    var searchText = ""
    var filterNodeClass: EditableNodeClass?

    // Editing state
    var isEditing = false

    /// NodeSets that differ from their saved (created / imported) state;
    /// refreshed after each burst of edits. `isDirty(_:)` is exact.
    private(set) var dirtyNodeSetIds: Set<UUID> = []

    /// True when any open NodeSet has unsaved changes.
    var hasUnsavedChanges: Bool { !dirtyNodeSetIds.isEmpty }

    // Validation
    var validationErrors: [ValidationError] = []

    /// Undo manager of the editor window (set by the view). Edits register
    /// undo steps on it; nil disables undo (e.g. in tests).
    @ObservationIgnored weak var undoManager: UndoManager? {
        // Steps start at the state the manager first sees.
        didSet {
            guard undoManager !== oldValue else { return }
            resetUndoBaselines()
            undoManager?.limitNodeSetUndoLevels()
        }
    }

    /// The Save / Don't Save / Cancel question (replaceable in tests).
    @ObservationIgnored var confirmDiscard: @MainActor (NodeSetDiscardPrompt) -> NodeSetDiscardDecision =
        NodeSetDocumentGuard.ask
    /// The save panel (replaceable in tests).
    @ObservationIgnored var chooseSaveURL: @MainActor (String) -> URL? = NodeSetDocumentGuard.chooseSaveURL
    /// Save Anyway / Cancel before ⌘S / Save As writes a set with validation
    /// errors (document name, problem lines; replaceable in tests).
    @ObservationIgnored var confirmSaveWithErrors: @MainActor (String, [String]) -> Bool =
        NodeSetDocumentGuard.confirmSaveWithErrors
    /// Validation errors of the file written last (0 = clean). Callers that
    /// save through this view model read it instead of watching the toast.
    private(set) var lastSaveErrorCount = 0

    @ObservationIgnored private var savedStates: [UUID: NodeSetSnapshot] = [:]
    @ObservationIgnored private var undoBaselines: [UUID: NodeSetSnapshot] = [:]
    /// File each NodeSet was last saved to (not the import source: saving
    /// must not overwrite a file the user only imported).
    private(set) var fileURLs: [UUID: URL] = [:]

    // Computed Properties

    /// Nodes of the selected set after class filter and search, in model
    /// order (stable while a name is typed, no re-sorting).
    var filteredNodes: [EditableNode] {
        guard let nodeSet = selectedNodeSet else { return [] }

        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard filterNodeClass != nil || !query.isEmpty else { return nodeSet.nodes }
        return nodeSet.nodes.filter { node in
            if let filter = filterNodeClass, node.nodeClass != filter { return false }
            guard !query.isEmpty else { return true }
            return node.displayName.localizedStandardContains(query)
                || node.browseName.localizedStandardContains(query)
                || node.nodeId.localizedStandardContains(query)
        }
    }

    var nodesByClass: [EditableNodeClass: [EditableNode]] {
        guard let nodeSet = selectedNodeSet else { return [:] }
        var result: [EditableNodeClass: [EditableNode]] = [:]
        for node in nodeSet.nodes {
            result[node.nodeClass, default: []].append(node)
        }
        return result
    }

    /// Node count per class in one pass (sidebar statistics).
    var nodeCountsByClass: [EditableNodeClass: Int] {
        var counts: [EditableNodeClass: Int] = [:]
        for node in selectedNodeSet?.nodes ?? [] { counts[node.nodeClass, default: 0] += 1 }
        return counts
    }

    // Document state

    /// Exact: the set differs from its saved (created / imported) state.
    func isDirty(_ nodeSet: EditableNodeSet) -> Bool {
        nodeSet.contentSignature() != savedStates[nodeSet.id]
    }

    /// Cached flag for badges (refreshed after edits).
    func isMarkedDirty(_ nodeSet: EditableNodeSet) -> Bool {
        dirtyNodeSetIds.contains(nodeSet.id)
    }

    func fileURL(of nodeSet: EditableNodeSet) -> URL? { fileURLs[nodeSet.id] }

    /// Register `nodeSet` as open document; `clean` sets its saved state.
    private func adopt(_ nodeSet: EditableNodeSet, clean: Bool) {
        let state = nodeSet.contentSignature()
        if clean { savedStates[nodeSet.id] = state }
        undoBaselines[nodeSet.id] = state
        nodeSets.append(nodeSet)
        selectedNodeSet = nodeSet
        selectedNode = nil
        refreshDirtyState()
    }

    private func resetUndoBaselines() {
        undoBaselines = Dictionary(nodeSets.map { ($0.id, $0.contentSignature()) }, uniquingKeysWith: { first, _ in first })
    }

    /// Refresh the cached unsaved-changes flags of all sets.
    func refreshDirtyState() {
        let dirty = Set(nodeSets.filter(isDirty).map(\.id))
        if dirty != dirtyNodeSetIds { dirtyNodeSetIds = dirty }
    }

    /// After a burst of edits: record the field edits of each set as one undo
    /// step and refresh the unsaved-changes flags. `force` records the steps
    /// although a field editor is still first responder (editing has just ended).
    func noteSettled(force: Bool = false) {
        var dirty = Set<UUID>()
        for nodeSet in nodeSets {
            let now = nodeSet.contentSignature()
            if now != savedStates[nodeSet.id] { dirty.insert(nodeSet.id) }
            guard let undoManager, force || !ProfessionalNodeSetEditorViewModel.isEditingText else { continue }
            if let baseline = undoBaselines[nodeSet.id], baseline != now {
                registerFieldEdits(of: nodeSet, from: baseline, undoManager: undoManager)
            }
            undoBaselines[nodeSet.id] = now
        }
        if dirty != dirtyNodeSetIds { dirtyNodeSetIds = dirty }
    }

    private func registerFieldEdits(of nodeSet: EditableNodeSet, from baseline: NodeSetSnapshot,
                                    undoManager: UndoManager) {
        nodeSet.registerUndoStep(from: baseline, instances: nodeSet.nodes, actionName: String(localized: "Edit"),
                                 undoManager: undoManager, afterRestore: restoreHandler(for: nodeSet))
    }

    // NodeSet Management

    func createNewNodeSet() {
        let nodeSet = EditableNodeSet()
        nodeSet.name = NodeSetNodeIds.uniqueName("NewNodeSet", existing: Set(nodeSets.map(\.name)))
        adopt(nodeSet, clean: true)
    }

    /// New NodeSet with the given metadata (the New NodeSet sheet).
    func createNodeSet(name: String, namespaceUri: String, version: String) {
        adopt(EditableNodeSet(name: name, namespaceUri: namespaceUri, version: version), clean: true)
    }

    func importNodeSet(from url: URL) async {
        isLoading = true
        errorMessage = nil
        importWarnings = []

        do {
            let didAccess = url.startAccessingSecurityScopedResource()
            defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
            let parser = NodeSetParser()
            let parsed = try await parser.parse(fileURL: url)
            // imported(from:) also maps definitions and the ns=0-based namespace table.
            let editable = EditableNodeSet.imported(from: parsed)
            importWarnings = parsed.warnings.map(\.message)
            adopt(editable, clean: true)
            if let first = importWarnings.first {
                ToastManager.postWarning(
                    String(localized: "NodeSet imported with warnings"),
                    message: String(localized: "\(importWarnings.count) items in \(url.lastPathComponent) could not be imported. First: \(first)"))
            }
        } catch is CancellationError {
            // Cancelled: nothing to report.
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }

        isLoading = false
    }

    /// Close without asking (the view asks first, see `isDirty`).
    func closeNodeSet(_ nodeSet: EditableNodeSet) {
        // Undo steps of a closed set would act on an invisible document.
        undoManager?.removeAllActions(withTarget: nodeSet)
        nodeSets.removeAll { $0.id == nodeSet.id }
        savedStates[nodeSet.id] = nil
        undoBaselines[nodeSet.id] = nil
        fileURLs[nodeSet.id] = nil
        if selectedNodeSet?.id == nodeSet.id {
            selectedNodeSet = nodeSets.first
            selectedNode = nil
        }
        refreshDirtyState()
    }

    /// Close after asking about unsaved changes; false when cancelled.
    @discardableResult
    func requestClose(_ nodeSet: EditableNodeSet) -> Bool {
        if isDirty(nodeSet) {
            switch confirmDiscard(NodeSetDiscardPrompt(documentName: nodeSet.name, reason: .close)) {
            case .cancel: return false
            case .save: guard saveSynchronously(nodeSet) else { return false }
            case .discard: break
            }
        }
        closeNodeSet(nodeSet)
        return true
    }

    /// For the app's quit handling: asks about every NodeSet with unsaved
    /// changes; true when quitting may proceed.
    func prepareForTermination() -> Bool {
        let dirty = nodeSets.filter(isDirty)
        guard !dirty.isEmpty else { return true }
        let prompt = NodeSetDiscardPrompt(documentName: dirty[0].name, reason: .quit, documentCount: dirty.count)
        switch confirmDiscard(prompt) {
        case .cancel: return false
        case .discard: return true
        case .save: return dirty.allSatisfy { saveSynchronously($0) }
        }
    }

    func duplicateNodeSet(_ nodeSet: EditableNodeSet) {
        let copy = EditableNodeSet(
            name: "\(nodeSet.name)_Copy",
            namespaceUri: nodeSet.namespaceUri,
            version: nodeSet.version
        )

        copy.namespaceUris = nodeSet.namespaceUris.map {
            EditableNamespace(index: $0.index, uri: $0.uri)
        }
        copy.modelNamespaceIndex = nodeSet.modelNamespaceIndex
        copy.publicationDate = nodeSet.publicationDate
        copy.additionalModels = nodeSet.additionalModels
        copy.extensionsXml = nodeSet.extensionsXml
        copy.aliases = nodeSet.aliases.map {
            EditableAlias(name: $0.name, nodeId: $0.nodeId)
        }
        copy.nodes = nodeSet.nodes.map { $0.duplicate() }
        copy.requiredModels = nodeSet.requiredModels.map {
            EditableRequiredModel(modelUri: $0.modelUri, version: $0.version, publicationDate: $0.publicationDate,
                                  extraAttributes: $0.extraAttributes)
        }
        copy.modelExtraAttributes = nodeSet.modelExtraAttributes
        // Reseed so the copy's generator continues past its highest node id.
        copy.reseedNodeIdCounter()

        // Never saved: counts as unsaved.
        adopt(copy, clean: false)
    }

    // Saving

    /// ⌘S: write the set to its file, or ask for one. Validation errors do
    /// not block saving; the user is asked (unless turned off) and they are reported.
    @discardableResult
    func save(_ nodeSet: EditableNodeSet, configuration: NodeSetExportConfiguration = .forSaving) async -> Bool {
        guard let url = fileURLs[nodeSet.id] ?? chooseSaveURL("\(nodeSet.name).NodeSet2.xml") else { return false }
        return await save(nodeSet, to: url, configuration: configuration, askOnErrors: true)
    }

    @discardableResult
    func saveAs(_ nodeSet: EditableNodeSet, configuration: NodeSetExportConfiguration = .forSaving) async -> Bool {
        guard let url = chooseSaveURL("\(nodeSet.name).NodeSet2.xml") else { return false }
        return await save(nodeSet, to: url, configuration: configuration, askOnErrors: true)
    }

    /// `askOnErrors`: ask before writing a set with validation errors
    /// (false for callers that report them themselves, e.g. the export sheet).
    @discardableResult
    func save(_ nodeSet: EditableNodeSet, to url: URL, configuration: NodeSetExportConfiguration = .forSaving,
              askOnErrors: Bool = false) async -> Bool {
        let state = nodeSet.contentSignature()
        isLoading = true
        defer { isLoading = false }
        do {
            let result = try await nodeSet.exportInBackground(configuration: configuration)
            // A set closed during the export is not asked about (as in the
            // professional editor); markSaved ignores it.
            if askOnErrors, result.hasErrors, nodeSets.contains(where: { $0 === nodeSet }),
               !confirmSaveWithErrors(nodeSet.name, NodeSetDocumentGuard.problemLines(result.warnings)) {
                return false
            }
            try NodeSetDocumentGuard.write(result.xml, to: url)
            markSaved(nodeSet, state: state, url: url, errors: result.warnings.filter { $0.severity == .error }.count)
            return true
        } catch is CancellationError {
            return false
        } catch {
            errorMessage = error.localizedDescription
            showError = true
            return false
        }
    }

    /// Synchronous save for the discard prompts (Close / Quit).
    func saveSynchronously(_ nodeSet: EditableNodeSet) -> Bool {
        guard let url = fileURLs[nodeSet.id] ?? chooseSaveURL("\(nodeSet.name).NodeSet2.xml") else { return false }
        let state = nodeSet.contentSignature()
        let result = NodeSetExporter(configuration: .forSaving).export(nodeSet)
        do {
            try NodeSetDocumentGuard.write(result.xml, to: url)
        } catch {
            errorMessage = error.localizedDescription
            showError = true
            return false
        }
        markSaved(nodeSet, state: state, url: url, errors: result.warnings.filter { $0.severity == .error }.count)
        return true
    }

    /// `nodeSet` as of `state` is stored in `url` (also used by the export
    /// sheet). Ignored for a set closed while it was being exported.
    func markSaved(_ nodeSet: EditableNodeSet, state: NodeSetSnapshot, url: URL?, errors: Int = 0) {
        guard nodeSets.contains(where: { $0 === nodeSet }) else { return }
        lastSaveErrorCount = errors
        savedStates[nodeSet.id] = state
        if let url { fileURLs[nodeSet.id] = url }
        refreshDirtyState()
        if errors > 0 {
            ToastManager.postWarning(String(localized: "Saved with errors"),
                                     message: String(localized: "\(errors) problems were found. Use Validate to see them."))
        }
    }

    // Node Management

    func createNode(ofClass nodeClass: EditableNodeClass) {
        guard let nodeSet = selectedNodeSet else { return }

        // Unique default name; the BrowseName follows DisplayName edits.
        let browseName = nodeSet.uniqueBrowseName("New\(nodeClass.rawValue)")
        let node = EditableNode(
            nodeId: nodeSet.generateNodeId(),
            browseName: browseName,
            displayName: NodeSetXML.localBrowseName(browseName),
            nodeClass: nodeClass
        )
        Self.addDefaultTypeReferences(to: node)

        undoable(String(localized: "Add Node"), on: nodeSet) {
            nodeSet.addNode(node)
        }
        selectedNode = node
    }

    /// Default HasTypeDefinition (instances) / HasSubtype (types) of a new node.
    static func addDefaultTypeReferences(to node: EditableNode) {
        switch node.nodeClass {
        case .object:
            if node.typeDefinitionId().isEmpty { node.setTypeDefinition("i=58") } // BaseObjectType
        case .variable:
            if node.typeDefinitionId().isEmpty { node.setTypeDefinition("i=63") } // BaseDataVariableType
            if node.dataType.isEmpty { node.dataType = "String" }
        case .objectType:
            if node.supertypeId().isEmpty { node.setSupertype("i=58") }  // BaseObjectType
        case .variableType:
            if node.supertypeId().isEmpty { node.setSupertype("i=62") }  // BaseVariableType
        case .referenceType:
            if node.supertypeId().isEmpty { node.setSupertype("i=31") }  // References
        case .dataType:
            if node.supertypeId().isEmpty { node.setSupertype("i=24") }  // BaseDataType
        case .method, .view:
            break
        }
    }

    /// Add a pre-configured node (wizard). Missing type references get their
    /// defaults; with `parent` the node is placed under it by an inverse
    /// `referenceType` reference (types: HasSubtype).
    func addNode(_ node: EditableNode, parent: String = "", referenceType: String = "") {
        guard let nodeSet = selectedNodeSet else { return }
        let parentId = parent.trimmingCharacters(in: .whitespaces)
        if !parentId.isEmpty {
            switch node.nodeClass {
            case .objectType, .variableType, .referenceType, .dataType:
                node.setSupertype(parentId, aliases: nodeSet.aliasMap)
            case .object, .variable, .method, .view:
                node.references.append(EditableReference(
                    referenceType: referenceType.isEmpty ? Self.defaultPlacement(for: node.nodeClass) : referenceType,
                    isForward: false, targetNodeId: parentId))
                node.parentNodeId = parentId
            }
        }
        Self.addDefaultTypeReferences(to: node)

        undoable(String(localized: "Add Node"), on: nodeSet) {
            nodeSet.addNode(node)
        }
        selectedNode = node
    }

    /// Hierarchical reference that places a new instance under its parent.
    static func defaultPlacement(for nodeClass: EditableNodeClass, propertyLike: Bool = false) -> String {
        switch nodeClass {
        case .object, .view: return "Organizes"
        case .variable: return propertyLike ? "HasProperty" : "HasComponent"
        default: return "HasComponent"
        }
    }

    func deleteNode(_ node: EditableNode) {
        deleteNodes([node])
    }

    /// Nodes removed together with `nodes` (the subtrees they own), for the
    /// confirmation message.
    func dependentNodes(of nodes: [EditableNode]) -> [EditableNode] {
        selectedNodeSet?.descendants(of: nodes) ?? []
    }

    /// Delete nodes with the subtrees they own as one undo step; references
    /// to them are removed from the remaining nodes.
    func deleteNodes(_ nodes: [EditableNode]) {
        guard let nodeSet = selectedNodeSet, !nodes.isEmpty else { return }
        let name = nodes.count == 1 ? String(localized: "Delete Node") : String(localized: "Delete Nodes")
        let removed = undoable(name, on: nodeSet) {
            nodeSet.removeNodes(nodes)
        }
        let removedIds = Set(removed.map(\.id))
        if let selected = selectedNode, removedIds.contains(selected.id) {
            selectedNode = nil
        }
        if let reference = selectedReference,
           !nodeSet.nodes.contains(where: { $0.references.contains { $0.id == reference.id } }) {
            selectedReference = nil
        }
    }

    func duplicateNode(_ node: EditableNode) {
        guard let nodeSet = selectedNodeSet else { return }
        let copy = undoable(String(localized: "Duplicate Node"), on: nodeSet) {
            nodeSet.duplicateNode(node)
        }
        selectedNode = copy
    }

    /// Change a node's NodeId together with every use of it in the set.
    /// Refused (with a message) for an empty, malformed or used NodeId.
    @discardableResult
    func renameNodeId(of node: EditableNode, to newValue: String) -> Bool {
        let trimmed = newValue.trimmingCharacters(in: .whitespaces)
        guard trimmed != node.nodeId else { return true }
        guard let nodeSet = selectedNodeSet else { return false }
        guard NodeSetStandardIds.isNodeId(trimmed) else {
            errorMessage = String(localized: "\(trimmed) is not a valid NodeId (expected ns=N;i=…, s=…, g=… or b=…).")
            showError = true
            return false
        }
        guard !nodeSet.nodes.contains(where: { $0.nodeId == trimmed }) else {
            errorMessage = String(localized: "The NodeId \(trimmed) is already used.")
            showError = true
            return false
        }
        let old = node.nodeId
        undoable(String(localized: "Change NodeId"), on: nodeSet) {
            if nodeSet.nodes.contains(where: { $0 !== node && $0.nodeId == old }) {
                // A duplicate keeps the old NodeId (and the references to it).
                node.nodeId = trimmed
                nodeSet.noteAssignedNodeId(trimmed)
            } else {
                nodeSet.renameNodeId(from: old, to: trimmed)
            }
        }
        return true
    }

    /// Places that refer to `node` (references, parents, data types, …).
    func usages(of node: EditableNode) -> [NodeSetNodeUsage] {
        selectedNodeSet?.usages(of: node.nodeId) ?? []
    }

    /// Change a type node's supertype (inverse HasSubtype).
    func setSupertype(of node: EditableNode, to nodeId: String) {
        guard let nodeSet = selectedNodeSet, node.supertypeId(aliases: nodeSet.aliasMap) != nodeId else { return }
        undoable(String(localized: "Change Supertype"), on: nodeSet) {
            node.setSupertype(nodeId, aliases: nodeSet.aliasMap)
        }
    }

    /// Change an instance's type definition (HasTypeDefinition).
    func setTypeDefinition(of node: EditableNode, to nodeId: String) {
        guard let nodeSet = selectedNodeSet, node.typeDefinitionId(aliases: nodeSet.aliasMap) != nodeId else { return }
        undoable(String(localized: "Change Type"), on: nodeSet) {
            node.setTypeDefinition(nodeId, aliases: nodeSet.aliasMap)
        }
    }

    /// Run a structural edit as one undo step. Pending field edits are
    /// recorded first as their own step; after undo / redo the selection is
    /// checked and the unsaved-changes state refreshed.
    @discardableResult
    private func undoable<Result>(_ actionName: String, on nodeSet: EditableNodeSet,
                                  _ change: () -> Result) -> Result {
        if let undoManager, let baseline = undoBaselines[nodeSet.id], baseline != nodeSet.contentSignature() {
            registerFieldEdits(of: nodeSet, from: baseline, undoManager: undoManager)
        }
        let result = nodeSet.performUndoable(actionName, undoManager: undoManager,
                                             afterRestore: restoreHandler(for: nodeSet), change)
        if undoManager != nil { undoBaselines[nodeSet.id] = nodeSet.contentSignature() }
        refreshDirtyState()
        return result
    }

    private func restoreHandler(for nodeSet: EditableNodeSet) -> @MainActor () -> Void {
        { [weak self, weak nodeSet] in
            guard let self, let nodeSet else { return }
            self.undoBaselines[nodeSet.id] = nodeSet.contentSignature()
            self.refreshDirtyState()
            if let selected = self.selectedNode, !nodeSet.nodes.contains(where: { $0 === selected }) {
                self.selectedNode = nil
            }
            if let reference = self.selectedReference,
               !nodeSet.nodes.contains(where: { $0.references.contains { $0 === reference } }) {
                self.selectedReference = nil
            }
        }
    }

    /// An edit of the selected NodeSet as one undo step (plain change without one).
    private func undoableEdit(_ actionName: String, _ change: () -> Void) {
        guard let nodeSet = selectedNodeSet else { return change() }
        undoable(actionName, on: nodeSet, change)
    }

    // Reference Management

    func addReference(to node: EditableNode) {
        let ref = EditableReference()
        undoableEdit(String(localized: "Add Reference")) { node.addReference(ref) }
        selectedReference = ref
    }

    func deleteReference(_ ref: EditableReference, from node: EditableNode) {
        undoableEdit(String(localized: "Delete Reference")) { node.removeReference(ref) }
        if selectedReference?.id == ref.id {
            selectedReference = nil
        }
    }

    // Arguments

    func addArgument(to node: EditableNode, output: Bool) {
        undoableEdit(String(localized: "Add Argument")) {
            if output {
                node.outputArguments.append(EditableArgument(name: "output\(node.outputArguments.count + 1)"))
            } else {
                node.inputArguments.append(EditableArgument(name: "input\(node.inputArguments.count + 1)"))
            }
        }
    }

    // Namespace Management

    func addNamespace() {
        guard let nodeSet = selectedNodeSet else { return }
        undoable(String(localized: "Add Namespace"), on: nodeSet) {
            nodeSet.addNamespace("http://example.org/namespace\(nodeSet.namespaceUris.count)/")
        }
    }

    /// Remove a namespace. Refused (with a message) for ns=0, the model
    /// namespace and namespaces still in use; higher indices are renumbered
    /// together with every NodeId that uses them.
    func removeNamespace(at index: Int) {
        guard let nodeSet = selectedNodeSet else { return }
        let result = undoable(String(localized: "Remove Namespace"), on: nodeSet) {
            nodeSet.removeNamespace(at: index)
        }
        switch result {
        case .removed:
            break
        case .protected:
            errorMessage = String(localized: "Namespace ns=\(index) cannot be removed: ns=0 and the model's own namespace are required.")
            showError = true
        case .inUse(let count):
            errorMessage = String(localized: "Namespace ns=\(index) is still used \(count) times by NodeIds, BrowseNames, references, data types or values. Remove those uses first.")
            showError = true
        }
    }

    // Alias Management

    func addAlias() {
        guard let nodeSet = selectedNodeSet else { return }
        undoable(String(localized: "Add Alias"), on: nodeSet) {
            nodeSet.aliases.append(EditableAlias(name: "NewAlias", nodeId: "i=1"))
        }
    }

    func removeAlias(_ alias: EditableAlias) {
        guard let nodeSet = selectedNodeSet else { return }
        undoable(String(localized: "Remove Alias"), on: nodeSet) {
            nodeSet.aliases.removeAll { $0.id == alias.id }
        }
    }

    // Validation

    struct ValidationError: Identifiable {
        let id = UUID()
        let nodeId: String?
        let field: String
        let message: String
        let severity: Severity

        enum Severity {
            case error, warning, info

            init(_ severity: NodeSetExportResult.ExportWarning.Severity) {
                switch severity {
                case .error: self = .error
                case .warning: self = .warning
                case .info: self = .info
                }
            }
        }
    }

    /// Runs the same checks as the export (`NodeSetValidator`).
    func validate() -> Bool {
        validationErrors = []
        guard let nodeSet = selectedNodeSet else { return true }

        validationErrors = NodeSetValidator.validate(nodeSet.snapshot()).map {
            ValidationError(nodeId: $0.nodeId, field: $0.field, message: $0.message,
                            severity: ValidationError.Severity($0.severity))
        }
        return validationErrors.filter { $0.severity == .error }.isEmpty
    }

    /// Select the node with `nodeId` in the selected set (validation rows).
    @discardableResult
    func selectNode(withId nodeId: String?) -> Bool {
        guard let nodeId, let node = selectedNodeSet?.nodes.first(where: { $0.nodeId == nodeId }) else { return false }
        selectedNode = node
        return true
    }

    // Export

    /// Synchronous export of the selected set (small sets, previews).
    func exportToXML(configuration: NodeSetExportConfiguration = .default) -> NodeSetExportResult? {
        guard let nodeSet = selectedNodeSet else { return nil }
        let exporter = NodeSetExporter(configuration: configuration)
        return exporter.export(nodeSet)
    }

    /// Export off the main actor (snapshot taken now). Cancellable.
    func exportInBackground(configuration: NodeSetExportConfiguration = .default) async throws -> NodeSetExportResult? {
        guard let nodeSet = selectedNodeSet else { return nil }
        return try await nodeSet.exportInBackground(configuration: configuration)
    }

    /// C++ generation off the main actor (snapshot taken now). Cancellable.
    func generateCppCode(configuration: CppCodeGeneratorConfiguration = .default) async throws -> CppCodeGeneratorResult? {
        guard let nodeSet = selectedNodeSet else { return nil }
        return try await nodeSet.generateCppCodeInBackground(configuration: configuration)
    }

    func saveToFile(url: URL, configuration: NodeSetExportConfiguration = .default) async throws {
        guard let nodeSet = selectedNodeSet else {
            throw NSError(domain: "NodeSetEditor", code: -1, userInfo: [NSLocalizedDescriptionKey: String(localized: "No NodeSet selected")])
        }
        let state = nodeSet.contentSignature()
        let result = try await nodeSet.exportInBackground(configuration: configuration)
        try NodeSetDocumentGuard.write(result.xml, to: url)
        markSaved(nodeSet, state: state, url: url)
    }

    /// Generate and write a C++ bundle; edited method / main files are kept.
    func saveCppToFolder(url: URL, configuration: CppCodeGeneratorConfiguration = .default) async throws -> CppBundleWriter.Report {
        guard let result = try await generateCppCode(configuration: configuration) else {
            throw NSError(domain: "NodeSetEditor", code: -1, userInfo: [NSLocalizedDescriptionKey: String(localized: "No NodeSet selected")])
        }
        return try CppBundleWriter.write(result, to: url)
    }
}

// Stored export options

extension NodeSetExportConfiguration {
    /// Options for writing the document itself (⌘S, Save As, save on close or
    /// quit). The file is the user's document, so values, descriptions and
    /// write masks are always written; switching them off in the Export sheet
    /// only affects that export. Formatting follows the last export.
    @MainActor static var forSaving: NodeSetExportConfiguration {
        let stored = Self.stored
        var configuration = NodeSetExportConfiguration.default
        configuration.includeXmlDeclaration = stored.includeXmlDeclaration
        configuration.includeSchemaLocation = stored.includeSchemaLocation
        configuration.prettyPrint = stored.prettyPrint
        return configuration
    }

    /// True when an export with these options keeps everything a save keeps,
    /// so the exported file can stand in for the document.
    var isLossless: Bool {
        includeValues && includeDocumentation && includeWriteMasks && includeExtensions
    }

    /// Options of the last export (Export sheet). Kept in the same preferences
    /// store as the Settings values, so a test run never changes the user's
    /// last export choices.
    @MainActor static var stored: NodeSetExportConfiguration {
        get {
            let defaults = AppSettings.defaults
            var configuration = NodeSetExportConfiguration.default
            func flag(_ key: String, _ keyPath: WritableKeyPath<NodeSetExportConfiguration, Bool>) {
                if defaults.object(forKey: "nodeSetExport.\(key)") != nil {
                    configuration[keyPath: keyPath] = defaults.bool(forKey: "nodeSetExport.\(key)")
                }
            }
            flag("xmlDeclaration", \.includeXmlDeclaration)
            flag("schemaLocation", \.includeSchemaLocation)
            flag("documentation", \.includeDocumentation)
            flag("values", \.includeValues)
            flag("writeMasks", \.includeWriteMasks)
            flag("prettyPrint", \.prettyPrint)
            return configuration
        }
        set {
            let defaults = AppSettings.defaults
            defaults.set(newValue.includeXmlDeclaration, forKey: "nodeSetExport.xmlDeclaration")
            defaults.set(newValue.includeSchemaLocation, forKey: "nodeSetExport.schemaLocation")
            defaults.set(newValue.includeDocumentation, forKey: "nodeSetExport.documentation")
            defaults.set(newValue.includeValues, forKey: "nodeSetExport.values")
            defaults.set(newValue.includeWriteMasks, forKey: "nodeSetExport.writeMasks")
            defaults.set(newValue.prettyPrint, forKey: "nodeSetExport.prettyPrint")
        }
    }
}
