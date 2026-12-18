//
//  ProfessionalNodeSetEditorViewModel.swift
//  OPC_player
//
//  ViewModel for Professional NodeSet Editor with full OPC UA modeling features
//  Supports: Types, Data Types, Methods, Events, Alarms, State Machines,
//  Programs, Interfaces, Access Control, Historical Data
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//
//  Document semantics: the project has a file (`documentURL`) and a saved
//  state; New / Open / Quit ask before unsaved changes are discarded, Open
//  replaces the project (merging is the explicit "Import into Project").
//  Every edit is undoable: structural actions as named steps, field edits
//  as one step per burst of edits.
//

import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import os.log

@MainActor
@Observable
final class ProfessionalNodeSetEditorViewModel {
    // State

    private(set) var currentProject: NodeSetProject?
    var selectedItem: SelectedItem?

    var isLoading = false
    var errorMessage: String?
    var showError = false
    /// Non-fatal problems of the last import (values that could not be represented).
    var importWarnings: [String] = []
    /// Result of the last "Import into Project" (merge).
    private(set) var lastMergeResult: NodeSetProject.MergeResult?

    var validationErrors: [ValidationError] = []

    /// Set by the lists (context menu, Delete key); the editor view asks for
    /// confirmation and deletes.
    var pendingDeletionRequest: UUID?

    /// True when the project differs from its saved (or opened / created)
    /// state. Refreshed after each burst of edits; `isDirty` is exact.
    private(set) var hasUnsavedChanges = false
    /// File the project was opened from or last saved to (⌘S writes there).
    private(set) var documentURL: URL?

    /// Undo manager of the editor window (set by the view); nil disables undo.
    @ObservationIgnored weak var undoManager: UndoManager? {
        // Field edits that have not settled yet become a step on the manager
        // that saw them; the new manager starts after them, so a window
        // switch does not leave them undoable nowhere.
        willSet {
            if newValue !== undoManager, undoManager != nil { noteSettled(force: true) }
        }
        // Steps start at the state the manager first sees.
        didSet {
            guard undoManager !== oldValue else { return }
            undoBaseline = currentProject?.snapshot()
            undoManager?.limitNodeSetUndoLevels()
        }
    }

    /// Editor view that set `undoManager`. The editor can be shown twice
    /// (main window tab and its own window), and a replaced view may
    /// disappear after its successor appeared: only the current owner
    /// releases the manager.
    @ObservationIgnored private var undoManagerOwner: UUID?

    /// The editor view `owner` hands over its window's undo manager.
    func adoptUndoManager(_ manager: UndoManager, owner: UUID) {
        undoManager = manager
        undoManagerOwner = owner
    }

    /// The editor view `owner` disappears: its manager stops receiving steps
    /// unless another editor has taken over meanwhile.
    func releaseUndoManager(owner: UUID) {
        guard undoManagerOwner == owner else { return }
        undoManager = nil
        undoManagerOwner = nil
    }

    /// The Save / Don't Save / Cancel question (replaceable in tests).
    @ObservationIgnored var confirmDiscard: @MainActor (NodeSetDiscardPrompt) -> NodeSetDiscardDecision =
        NodeSetDocumentGuard.ask
    /// The save panel (replaceable in tests).
    @ObservationIgnored var chooseSaveURL: @MainActor (String) -> URL? = NodeSetDocumentGuard.chooseSaveURL
    /// Save Anyway / Cancel before ⌘S / Save As writes a project with
    /// validation errors (document name, problem lines; replaceable in tests).
    @ObservationIgnored var confirmSaveWithErrors: @MainActor (String, [String]) -> Bool =
        NodeSetDocumentGuard.confirmSaveWithErrors
    /// Validation errors of the file written last (0 = clean). Callers that
    /// save through this view model read it instead of watching the toast.
    private(set) var lastSaveErrorCount = 0

    @ObservationIgnored private var savedState: NodeSetProjectSnapshot?
    @ObservationIgnored private var undoBaseline: NodeSetProjectSnapshot?
    /// Crash-recovery copies (NodeSetAutosave); switched on by the editor
    /// view through `enableAutosave()`, so tests and headless use never
    /// touch the recovery file.
    @ObservationIgnored var isAutosaveEnabled = false
    /// Opened and saved files go to the system's recent documents (File ▸
    /// Open Recent); off by default so tests do not fill the user's list.
    @ObservationIgnored var recordsRecentDocuments = false
    /// A recovery copy of an earlier session is waiting for the user's
    /// decision; until then autosave stays off, so the copy is neither
    /// overwritten nor removed by New / Open.
    @ObservationIgnored private var recoveryState = RecoveryState.unchecked
    private enum RecoveryState {
        case unchecked, pending, resolved
        /// Restore failed or was cancelled: autosave stays off this launch.
        case keptCopy
    }
    @ObservationIgnored private var lastAutosave: ContinuousClock.Instant?
    @ObservationIgnored private var autosaveTask: Task<Void, Never>?

    /// NodeId → label of project nodes, elements, catalog entries and
    /// standard types; rebuilt after edits (not per lookup).
    private(set) var labelIndex: [String: String] = [:]

    // Selection Type

    enum SelectedItem {
        case objectType(EditableNode)
        case variableType(EditableNode)
        case dataType(EditableNode)
        case structure(EditableStructuredDataType)
        case enumeration(EditableEnumeration)
        case method(EditableNode)
        case eventType(EditableEventType)
        case alarmType(EditableAlarmType)
        case stateMachine(EditableStateMachine)
        case program(EditableProgram)
        case interface(EditableInterface)
        case object(EditableNode)
        case variable(EditableNode)

        /// Stable identity of the selected model object (list selection tag).
        var id: UUID {
            switch self {
            case .objectType(let n), .variableType(let n), .dataType(let n),
                 .method(let n), .object(let n), .variable(let n):
                return n.id
            case .structure(let s):     return s.id
            case .enumeration(let e):   return e.id
            case .eventType(let e):     return e.id
            case .alarmType(let a):     return a.id
            case .stateMachine(let s):  return s.id
            case .program(let p):       return p.id
            case .interface(let i):     return i.id
            }
        }

        var nodeId: String {
            switch self {
            case .objectType(let n), .variableType(let n), .dataType(let n),
                 .method(let n), .object(let n), .variable(let n):
                return n.nodeId
            case .structure(let s):     return s.nodeId
            case .enumeration(let e):   return e.nodeId
            case .eventType(let e):     return e.nodeId
            case .alarmType(let a):     return a.nodeId
            case .stateMachine(let s):  return s.nodeId
            case .program(let p):       return p.nodeId
            case .interface(let i):     return i.nodeId
            }
        }

        var displayName: String {
            switch self {
            case .objectType(let n), .variableType(let n), .dataType(let n),
                 .method(let n), .object(let n), .variable(let n):
                return n.displayName.isEmpty ? n.browseName : n.displayName
            case .structure(let s):     return s.name
            case .enumeration(let e):   return e.name
            case .eventType(let e):     return e.name
            case .alarmType(let a):     return a.name
            case .stateMachine(let s):  return s.name
            case .program(let p):       return p.name
            case .interface(let i):     return i.name
            }
        }
    }

    /// NodeId of whatever is currently selected.
    var selectedNodeId: String? { selectedItem?.nodeId }

    /// Live search text for the editor lists (matches displayName / browseName
    /// / nodeId). Empty string = show everything.
    var searchText: String = "" {
        didSet { normalizedSearch = searchText.trimmingCharacters(in: .whitespaces) }
    }
    @ObservationIgnored private var normalizedSearch = ""

    // Labels

    /// "DisplayName  (NodeId)" for a NodeId of the project, a loaded
    /// specification or a standard ns=0 node; the NodeId itself otherwise.
    func resolvedLabel(forNodeId nodeId: String) -> String {
        guard !nodeId.isEmpty else { return "—" }
        if let name = labelIndex[nodeId] ?? labelIndex[Self.normalizedStandardId(nodeId)] {
            return "\(name)  (\(nodeId))"
        }
        return nodeId
    }

    private static func normalizedStandardId(_ nodeId: String) -> String {
        nodeId.hasPrefix("ns=0;") ? String(nodeId.dropFirst(5)) : nodeId
    }

    /// Standard ns=0 types and reference types by NodeId.
    private static let standardLabels: [String: String] = {
        var labels: [String: String] = [:]
        for (name, id) in NodeSetStandardIds.dataTypes where labels["i=\(id)"] == nil { labels["i=\(id)"] = name }
        for (name, id) in NodeSetStandardIds.referenceTypes { labels["i=\(id)"] = name }
        for entry in StandardEventTypes.all { labels[entry.nodeId] = entry.name }
        for type in EditableAlarmType.AlarmBaseType.allCases { labels[type.nodeId] = type.rawValue }
        let objectTypes: [String: String] = [
            "i=58": "BaseObjectType", "i=61": "FolderType", "i=62": "BaseVariableType",
            "i=63": "BaseDataVariableType", "i=68": "PropertyType", "i=85": "Objects",
            "i=84": "Root", "i=86": "Types", "i=87": "Views", "i=2253": "Server",
            "i=2771": "FiniteStateMachineType", "i=2299": "StateMachineType", "i=2307": "StateType",
            "i=2309": "InitialStateType", "i=2310": "TransitionType", "i=2391": "ProgramStateMachineType",
            "i=17602": "BaseInterfaceType", "i=8995": "TwoStateVariableType", "i=2929": "ShelvedStateMachineType",
            "i=78": "Mandatory", "i=80": "Optional", "i=11508": "MandatoryPlaceholder",
            "i=11509": "OptionalPlaceholder", "i=83": "ExposesItsArray"
        ]
        labels.merge(objectTypes) { _, new in new }
        return labels
    }()

    /// Rebuild the label index (once per burst of edits, not per lookup).
    func refreshLabels() {
        var labels = Self.standardLabels
        guard let project = currentProject else {
            labelIndex = labels
            choices = TypeChoices()
            return
        }
        for entry in project.catalog {
            labels[entry.nodeId] = entry.displayName.isEmpty ? NodeSetXML.localBrowseName(entry.browseName) : entry.displayName
        }
        for node in project.allGenericNodes where !node.nodeId.isEmpty {
            let name = node.displayName.isEmpty ? node.browseName : node.displayName
            if !name.isEmpty { labels[node.nodeId] = name }
        }
        func add(_ nodeId: String, _ name: String) {
            if !nodeId.isEmpty && !name.isEmpty { labels[nodeId] = name }
        }
        project.structures.forEach { add($0.nodeId, $0.name) }
        (project.enumerations + project.optionSets).forEach { add($0.nodeId, $0.name) }
        project.eventTypes.forEach { add($0.nodeId, $0.name) }
        project.alarmTypes.forEach { add($0.nodeId, $0.name) }
        for sm in project.stateMachines {
            add(sm.nodeId, sm.name)
            sm.states.forEach { add($0.nodeId, $0.name) }
            sm.transitions.forEach { add($0.nodeId, $0.name) }
        }
        project.programs.forEach { add($0.nodeId, $0.name) }
        project.interfaces.forEach { add($0.nodeId, $0.name) }
        if labels != labelIndex { labelIndex = labels }
        let newChoices = makeChoices(project)
        if newChoices != choices { choices = newChoices }
    }

    /// True when the node matches the current search text (case- and
    /// diacritic-insensitive substring on displayName, browseName or nodeId).
    func matchesSearch(displayName: String, browseName: String, nodeId: String) -> Bool {
        let query = normalizedSearch
        guard !query.isEmpty else { return true }
        return displayName.localizedStandardContains(query)
            || browseName.localizedStandardContains(query)
            || nodeId.localizedStandardContains(query)
    }

    var isSearching: Bool { !normalizedSearch.isEmpty }

    // Document state

    /// Exact: the project differs from its saved (opened / created) state.
    var isDirty: Bool {
        guard let project = currentProject else { return false }
        return project.snapshot() != savedState
    }

    /// Name shown in prompts and as default file name.
    var documentName: String {
        documentURL?.deletingPathExtension().lastPathComponent ?? currentProject?.name ?? String(localized: "Untitled")
    }

    /// Make `project` the document without asking (it counts as saved);
    /// used after the discard question and by tests.
    func adopt(_ project: NodeSetProject?, url: URL? = nil) {
        install(project, url: url)
    }

    /// Install `project` as the clean document (new / opened).
    private func install(_ project: NodeSetProject?, url: URL?) {
        if let old = currentProject { undoManager?.removeAllActions(withTarget: old) }
        currentProject = project
        documentURL = url
        selectedItem = nil
        validationErrors = []
        searchText = ""
        lastMergeResult = nil
        let state = project?.snapshot()
        savedState = state
        undoBaseline = state
        hasUnsavedChanges = false
        discardAutosave()
        refreshLabels()
    }

    /// After a burst of edits: record the field edits as one undo step,
    /// refresh the unsaved-changes flag and the label index. `force` records
    /// the step although a field editor is still first responder (editing of
    /// a text field has just ended).
    func noteSettled(force: Bool = false) {
        guard let project = currentProject else { return }
        let now = project.snapshot()
        if let undoManager, let baseline = undoBaseline, now != baseline, force || !Self.isEditingText {
            undoBaseline = registerStep(from: baseline, to: now, on: project, actionName: String(localized: "Edit"),
                                        undoManager: undoManager)
        } else if undoBaseline == nil {
            undoBaseline = now
        }
        let dirty = now != savedState
        if dirty != hasUnsavedChanges { hasUnsavedChanges = dirty }
        if dirty { scheduleAutosave(project) }
        refreshLabels()
    }

    // Crash recovery

    /// Write the crash-recovery copy, at most every `NodeSetAutosave.interval`.
    /// An edit inside the interval is written when the interval has passed,
    /// so the copy always ends with the last change, not the first of a burst.
    private func scheduleAutosave(_ project: NodeSetProject) {
        guard isAutosaveEnabled, autosaveTask == nil else { return }
        let elapsed = lastAutosave.map { ContinuousClock.now - $0 } ?? NodeSetAutosave.interval
        let delay = max(.zero, NodeSetAutosave.interval - elapsed)
        autosaveTask = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            // Cancelled by save / discard: the task slot may already belong to a newer write.
            guard !Task.isCancelled, let self else { return }
            // Saved or discarded meanwhile: no copy to keep.
            guard self.isAutosaveEnabled, self.currentProject === project, self.hasUnsavedChanges else {
                self.autosaveTask = nil
                return
            }
            self.lastAutosave = .now
            let written = project.snapshot()
            let snapshot = project.toEditableNodeSet().snapshot()
            let result = try? await NodeSetExporter.exportInBackground(snapshot)
            guard !Task.isCancelled else { return }
            self.autosaveTask = nil
            guard let result, self.currentProject === project, self.hasUnsavedChanges else { return }
            try? NodeSetAutosave.write(result.xml, to: NodeSetAutosave.fileURL)
            // Edits made while the export ran were not part of this copy:
            // write them once the interval has passed.
            if self.isAutosaveEnabled, project.snapshot() != written {
                self.scheduleAutosave(project)
            }
        }
    }

    private func discardAutosave() {
        autosaveTask?.cancel()
        autosaveTask = nil
        lastAutosave = nil
        if isAutosaveEnabled { NodeSetAutosave.remove() }
    }

    /// A recovery copy of a project with unsaved changes from a session that
    /// ended unexpectedly (to be offered at launch).
    static var hasRecoverableAutosave: Bool { NodeSetAutosave.recoverableFile != nil }

    /// Called when the editor appears: switches on crash-recovery copies.
    /// True when a copy of an earlier session must be offered first (the
    /// view asks and calls `resolveRecovery`); autosave stays off until then.
    func enableAutosave() -> Bool {
        switch recoveryState {
        case .pending:
            return true
        case .unchecked:
            recoveryState = .resolved
            if Self.hasRecoverableAutosave {
                recoveryState = .pending
                return true
            }
        case .keptCopy:
            return false
        case .resolved:
            break
        }
        isAutosaveEnabled = true
        return false
    }

    /// The user's answer to the recovery question. A failed or cancelled
    /// restore keeps the copy (autosave stays off, it is offered again next
    /// launch) rather than risking the only copy of the work.
    func resolveRecovery(restore: Bool) async {
        guard recoveryState == .pending else { return }
        if restore {
            guard await recoverAutosave() else {
                recoveryState = .keptCopy
                return
            }
        } else {
            discardRecoverableAutosave()
        }
        recoveryState = .resolved
        isAutosaveEnabled = true
    }

    /// Open the recovery copy as unsaved project (no file: ⌘S asks where).
    @discardableResult
    func recoverAutosave() async -> Bool {
        guard let url = NodeSetAutosave.recoverableFile,
              await openNodeSet(from: url) else { return false }
        documentURL = nil
        savedState = nil
        hasUnsavedChanges = true
        return true
    }

    /// Delete the recovery copy (the user declined to restore it).
    func discardRecoverableAutosave() {
        NodeSetAutosave.remove()
    }

    /// A text field is being edited: its own typing undo is active, a model
    /// step would interleave with it. The step is recorded when editing ends.
    static var isEditingText: Bool {
        (NSApp?.keyWindow?.firstResponder as? NSTextView)?.isFieldEditor == true
    }

    /// Register `before` → `after` (the current state, nil = take it) as an
    /// undo step; returns the current state.
    @discardableResult
    private func registerStep(from before: NodeSetProjectSnapshot, to after: NodeSetProjectSnapshot? = nil,
                              on project: NodeSetProject, actionName: String,
                              undoManager: UndoManager) -> NodeSetProjectSnapshot {
        project.registerUndoStep(from: before, after: after, actionName: actionName, undoManager: undoManager,
                                 afterRestore: { [weak self, weak project] in
            guard let self, let project, self.currentProject === project else { return }
            self.undoBaseline = project.snapshot()
            self.hasUnsavedChanges = self.undoBaseline != self.savedState
            self.reresolveSelection()
            self.refreshLabels()
        })
    }

    /// Run a structural edit as one named undo step. Pending field edits are
    /// recorded first as their own step.
    @discardableResult
    private func edit<Result>(_ actionName: String, _ change: (NodeSetProject) -> Result) -> Result? {
        guard let project = currentProject else { return nil }
        guard let undoManager else {
            let result = change(project)
            afterEdit(project, state: project.snapshot())
            return result
        }
        // Field edits since the last step become their own step first.
        let before: NodeSetProjectSnapshot
        if let baseline = undoBaseline {
            before = registerStep(from: baseline, on: project, actionName: String(localized: "Edit"),
                                  undoManager: undoManager)
        } else {
            before = project.snapshot()
        }
        let result = change(project)
        let after = registerStep(from: before, on: project, actionName: actionName, undoManager: undoManager)
        undoBaseline = after
        afterEdit(project, state: after)
        return result
    }

    private func afterEdit(_ project: NodeSetProject, state: NodeSetProjectSnapshot) {
        project.modifiedAt = Date()
        hasUnsavedChanges = state != savedState
        refreshLabels()
    }

    /// After undo / redo the selected objects may have been replaced.
    private func reresolveSelection() {
        guard let selected = selectedItem else { return }
        selectedItem = item(withId: selected.id)
    }

    // Document commands (File ▸ New / Open / Save, Quit)

    /// Ask before unsaved changes are discarded. True when the caller may
    /// continue (nothing to lose, saved, or the user chose Don't Save).
    /// `keepsRecoveryCopy`: "Don't Save" leaves the recovery copy in place
    /// (quit, where a later question can still cancel).
    func confirmDiscardIfNeeded(_ reason: NodeSetDiscardPrompt.Reason, keepsRecoveryCopy: Bool = false) -> Bool {
        guard currentProject != nil, isDirty else { return true }
        switch confirmDiscard(NodeSetDiscardPrompt(documentName: documentName, reason: reason)) {
        case .cancel: return false
        case .discard:
            if !keepsRecoveryCopy { discardAutosave() }
            return true
        case .save: return saveSynchronously()
        }
    }

    /// New project. Asks before discarding unsaved changes (unless the
    /// caller already did); false when the user cancelled.
    @discardableResult
    func createProject(name: String, namespaceUri: String, version: String,
                       discardingChanges: Bool = false) -> Bool {
        guard discardingChanges || confirmDiscardIfNeeded(.newDocument) else { return false }
        install(NodeSetProject(name: name, namespaceUri: namespaceUri, version: version), url: nil)
        return true
    }

    /// Open a NodeSet file as the project, replacing the current one (after
    /// asking about unsaved changes). Files saved by this editor reopen with
    /// all modeled elements. False when cancelled or failed.
    @discardableResult
    func openNodeSet(from url: URL, discardingChanges: Bool = false) async -> Bool {
        guard discardingChanges || confirmDiscardIfNeeded(.open) else { return false }
        guard let parsed = await parse(url) else { return false }
        let project = NodeSetProject(from: parsed)
        install(project, url: url)
        importWarnings = parsed.warnings.map(\.message) + project.openWarnings
        noteRecentDocument(url)
        return true
    }

    /// File ▸ Open Recent: the system list (NSDocumentController keeps a
    /// bookmark, so sandboxed access survives a relaunch). Not for the
    /// recovery copy, and only once the app has switched it on.
    private func noteRecentDocument(_ url: URL) {
        guard recordsRecentDocuments,
              url.standardizedFileURL != NodeSetAutosave.fileURL.standardizedFileURL else { return }
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
    }

    /// File ▸ Open (kept for the menu): opens the file as the project.
    @discardableResult
    func importNodeSet(from url: URL) async -> Bool {
        await openNodeSet(from: url)
    }

    /// Merge a NodeSet into the current project ("Import into Project");
    /// without a project the file is opened instead. The project keeps no
    /// file, so ⌘S does not overwrite the original with the merged model.
    @discardableResult
    func importIntoProject(from url: URL) async -> NodeSetProject.MergeResult? {
        guard currentProject != nil else {
            await openNodeSet(from: url)
            return nil
        }
        guard let parsed = await parse(url) else { return nil }
        let result = edit(String(localized: "Import into Project")) { $0.merge(from: parsed) }
        importWarnings = parsed.warnings.map(\.message)
        lastMergeResult = result
        documentURL = nil
        return result
    }

    private func parse(_ url: URL) async -> NodeSetParser.ParsedNodeSet? {
        isLoading = true
        errorMessage = nil
        importWarnings = []
        defer { isLoading = false }
        // false only means the URL carries no security scope (e.g. already
        // accessible); real access errors surface from the parser.
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        do {
            return try await NodeSetParser().parse(fileURL: url)
        } catch is CancellationError {
            return nil
        } catch {
            errorMessage = error.localizedDescription
            showError = true
            return nil
        }
    }

    /// ⌘S: write to the project's file, or ask for one. False when cancelled
    /// or failed (the error is shown).
    @discardableResult
    func save() async -> Bool {
        guard currentProject != nil else { return false }
        guard let url = documentURL ?? chooseSaveURL("\(documentName).NodeSet2.xml") else { return false }
        return await save(to: url, askOnErrors: true)
    }

    /// ⇧⌘S: always ask for the file.
    @discardableResult
    func saveAs() async -> Bool {
        guard currentProject != nil, let url = chooseSaveURL("\(documentName).NodeSet2.xml") else { return false }
        return await save(to: url, askOnErrors: true)
    }

    /// Export off the main actor and write `url` (the project data is
    /// embedded, so the file reopens losslessly). Validation errors do not
    /// block saving; with `askOnErrors` the user is asked first (unless
    /// turned off), and they are reported.
    @discardableResult
    func save(to url: URL, askOnErrors: Bool = false) async -> Bool {
        guard let project = currentProject else { return false }
        let state = project.snapshot()
        isLoading = true
        defer { isLoading = false }
        do {
            let result = try await NodeSetExporter.exportInBackground(project.toEditableNodeSet().snapshot())
            // A project replaced meanwhile (New / Open) is not asked about.
            if askOnErrors, result.hasErrors, currentProject === project,
               !confirmSaveWithErrors(documentName, NodeSetDocumentGuard.problemLines(result.warnings)) {
                return false
            }
            try NodeSetDocumentGuard.write(result.xml, to: url)
            // markSaved ignores a project replaced during the export (New /
            // Open meanwhile): the file holds the old one.
            markSaved(state, of: project, url: url, errors: result.warnings.filter { $0.severity == .error }.count)
            return true
        } catch is CancellationError {
            return false
        } catch {
            errorMessage = error.localizedDescription
            showError = true
            return false
        }
    }

    /// Synchronous save for the discard prompts (New / Open / Quit).
    func saveSynchronously() -> Bool {
        guard let project = currentProject,
              let url = documentURL ?? chooseSaveURL("\(documentName).NodeSet2.xml") else { return false }
        let state = project.snapshot()
        let result = NodeSetExporter().export(project.toEditableNodeSet().snapshot())
        do {
            try NodeSetDocumentGuard.write(result.xml, to: url)
        } catch {
            errorMessage = error.localizedDescription
            showError = true
            return false
        }
        markSaved(state, of: project, url: url, errors: result.warnings.filter { $0.severity == .error }.count)
        return true
    }

    /// `project` as of `state` is stored in `url`. Ignored when `project` is
    /// no longer the document (replaced while it was being exported), so the
    /// new project is neither marked saved nor bound to the old file.
    func markSaved(_ state: NodeSetProjectSnapshot, of project: NodeSetProject, url: URL?, errors: Int = 0) {
        guard currentProject === project else { return }
        lastSaveErrorCount = errors
        savedState = state
        if let url {
            documentURL = url
            noteRecentDocument(url)
        }
        hasUnsavedChanges = isDirty
        if !hasUnsavedChanges { discardAutosave() }
        if errors > 0 {
            ToastManager.postWarning(String(localized: "Saved with errors"),
                                     message: String(localized: "\(errors) problems were found. Use Validate to see them."))
        }
    }

    /// Close the project (asks about unsaved changes).
    @discardableResult
    func closeProject() -> Bool {
        guard confirmDiscardIfNeeded(.close) else { return false }
        install(nil, url: nil)
        return true
    }

    /// For the app's quit handling: true when quitting may proceed (the
    /// recovery copy is removed then: nothing unsaved is left behind).
    func prepareForTermination() -> Bool {
        guard confirmTermination() else { return false }
        finishTermination()
        return true
    }

    /// First half of `prepareForTermination`: asks about unsaved changes
    /// but keeps the recovery copy, because another question of the quit
    /// may still cancel it. True when quitting may proceed.
    func confirmTermination() -> Bool {
        confirmDiscardIfNeeded(.quit, keepsRecoveryCopy: true)
    }

    /// Second half, once the quit is certain: removes the recovery copy.
    func finishTermination() {
        discardAutosave()
    }

    // Companion specifications

    /// Add a companion specification file as dependency (RequiredModel +
    /// namespace + read-only catalog; its nodes are not copied).
    @discardableResult
    func addDependency(from url: URL, expectedModelUri: String? = nil) async -> NodeSetProjectDependency? {
        guard currentProject != nil, let parsed = await parse(url) else { return nil }
        if let expectedModelUri, let uri = parsed.models.first?.modelUri, uri != expectedModelUri {
            errorMessage = String(localized: "The file describes \(uri), not \(expectedModelUri).")
            showError = true
            return nil
        }
        var failure: (any Error)?
        let dependency = edit(String(localized: "Add Specification")) { project -> NodeSetProjectDependency? in
            do {
                return try project.addDependency(from: parsed)
            } catch {
                failure = error
                return nil
            }
        } ?? nil
        if let failure {
            errorMessage = failure.localizedDescription
            showError = true
        }
        return dependency
    }

    /// Remove a dependency; refused while project nodes use its namespace.
    func removeDependency(_ dependency: NodeSetProjectDependency) {
        let uses = edit(String(localized: "Remove Specification")) { $0.removeDependency(dependency) } ?? 0
        if uses > 0 {
            errorMessage = String(localized: "\(dependency.name) is still used \(uses) times by nodes of the project. Remove those uses first.")
            showError = true
        }
    }

    // Item Counts

    func itemCount(for category: ProfessionalNodeSetEditorView.ModelingCategory) -> Int {
        guard let project = currentProject else { return 0 }

        switch category {
        case .types:
            return project.objectTypes.count + project.variableTypes.count + project.referenceTypes.count
        case .dataTypes:
            return project.dataTypes.count + project.structures.count +
                   project.enumerations.count + project.optionSets.count
        case .methods:
            return project.methods.count
        case .events:
            return project.eventTypes.count + project.alarmTypes.count
        case .stateMachines:
            return project.stateMachines.count
        case .programs:
            return project.programs.count
        case .interfaces:
            return project.interfaces.count
        case .instances:
            return project.objects.count + project.variables.count
        }
    }

    // Create Types

    private func newNode(_ project: NodeSetProject, base: String, nodeClass: EditableNodeClass) -> EditableNode {
        let name = project.uniqueName(base)
        return EditableNode(nodeId: project.generateNodeId(), browseName: project.modelBrowseName(name),
                            displayName: name, nodeClass: nodeClass)
    }

    func createObjectType() {
        edit(String(localized: "Add Object Type")) { project in
            let node = newNode(project, base: "NewObjectType", nodeClass: .objectType)
            node.setSupertype("i=58") // BaseObjectType
            project.objectTypes.append(node)
            selectedItem = .objectType(node)
        }
    }

    func createVariableType() {
        edit(String(localized: "Add Variable Type")) { project in
            let node = newNode(project, base: "NewVariableType", nodeClass: .variableType)
            node.dataType = "String"
            node.valueRank = -1
            node.setSupertype("i=62") // BaseVariableType
            project.variableTypes.append(node)
            selectedItem = .variableType(node)
        }
    }

    func createReferenceType() {
        edit(String(localized: "Add Reference Type")) { project in
            let node = newNode(project, base: "NewReferenceType", nodeClass: .referenceType)
            node.symmetric = false
            node.setSupertype("i=31") // References
            project.referenceTypes.append(node)
            selectedItem = .dataType(node) // ReferenceTypes shown under dataType selection
        }
    }

    // Create Data Types

    func createStructure() {
        edit(String(localized: "Add Structure")) { project in
            let structure = EditableStructuredDataType(name: project.uniqueName("NewStructure"),
                                                       nodeId: project.generateNodeId())
            project.structures.append(structure)
            selectedItem = .structure(structure)
        }
    }

    func createEnumeration() {
        edit(String(localized: "Add Enumeration")) { project in
            let enumeration = EditableEnumeration(name: project.uniqueName("NewEnumeration"),
                                                  nodeId: project.generateNodeId(), isOptionSet: false)
            project.enumerations.append(enumeration)
            selectedItem = .enumeration(enumeration)
        }
    }

    func createOptionSet() {
        edit(String(localized: "Add Option Set")) { project in
            let optionSet = EditableEnumeration(name: project.uniqueName("NewOptionSet"),
                                                nodeId: project.generateNodeId(), isOptionSet: true)
            // Values are bit positions (0 is the first bit, not "no option").
            optionSet.addValue(EditableEnumValue(name: "Option0", value: 0))
            optionSet.addValue(EditableEnumValue(name: "Option1", value: 1))
            project.optionSets.append(optionSet)
            selectedItem = .enumeration(optionSet)
        }
    }

    /// Switch between enumeration and OptionSet; the element moves to the
    /// matching list (the values are converted to bit positions).
    func setOptionSet(_ enumeration: EditableEnumeration, _ isOptionSet: Bool) {
        guard enumeration.isOptionSet != isOptionSet else { return }
        edit(isOptionSet ? String(localized: "Make Option Set") : String(localized: "Make Enumeration")) { project in
            enumeration.isOptionSet = isOptionSet
            project.enumerations.removeAll { $0.id == enumeration.id }
            project.optionSets.removeAll { $0.id == enumeration.id }
            if isOptionSet { project.optionSets.append(enumeration) } else { project.enumerations.append(enumeration) }
        }
    }

    // Create Methods

    func createMethod() {
        edit(String(localized: "Add Method")) { project in
            let method = newNode(project, base: "NewMethod", nodeClass: .method)
            project.methods.append(method)
            selectedItem = .method(method)
        }
    }

    // Create Events & Alarms

    func createEventType() {
        edit(String(localized: "Add Event Type")) { project in
            let eventType = EditableEventType(name: project.uniqueName("NewEventType"),
                                              nodeId: project.generateNodeId(), baseEventType: "BaseEventType")
            project.eventTypes.append(eventType)
            selectedItem = .eventType(eventType)
        }
    }

    func createAlarmType() {
        edit(String(localized: "Add Alarm Type")) { project in
            let alarm = EditableAlarmType(name: project.uniqueName("NewAlarm"), baseType: .alarmConditionType)
            alarm.nodeId = project.generateNodeId()
            project.alarmTypes.append(alarm)
            selectedItem = .alarmType(alarm)
        }
    }

    func createConditionType() {
        edit(String(localized: "Add Condition Type")) { project in
            let eventType = EditableEventType(name: project.uniqueName("NewCondition"),
                                              nodeId: project.generateNodeId(), baseEventType: "ConditionType")
            project.eventTypes.append(eventType)
            selectedItem = .eventType(eventType)
        }
    }

    /// Add a property to an event or alarm type (with its own NodeId).
    func addProperty(event: EditableEventType? = nil, alarm: EditableAlarmType? = nil) {
        edit(String(localized: "Add Property")) { project in
            let count = (event?.properties.count ?? alarm?.properties.count ?? 0) + 1
            let property = EditableEventProperty(name: "Property\(count)", nodeId: project.generateNodeId())
            event?.addProperty(property)
            alarm?.properties.append(property)
        }
    }

    func removeProperty(_ property: EditableEventProperty, event: EditableEventType? = nil,
                        alarm: EditableAlarmType? = nil) {
        edit(String(localized: "Delete Property")) { project in
            event?.removeProperty(property)
            alarm?.removeProperty(property)
            project.removeReferences(to: [property.nodeId])
        }
    }

    // Create State Machines

    func createStateMachine() {
        edit(String(localized: "Add State Machine")) { project in
            let sm = EditableStateMachine(name: project.uniqueName("NewStateMachine"))
            sm.nodeId = project.generateNodeId()

            let idleState = EditableState(name: "Idle", stateNumber: 0)
            idleState.nodeId = project.generateNodeId()
            sm.addState(idleState)

            let runningState = EditableState(name: "Running", stateNumber: 1)
            runningState.nodeId = project.generateNodeId()
            sm.addState(runningState)

            let transition = EditableTransition(name: "IdleToRunning", from: idleState.nodeId, to: runningState.nodeId)
            transition.nodeId = project.generateNodeId()
            transition.transitionNumber = 1
            sm.addTransition(transition)

            project.stateMachines.append(sm)
            selectedItem = .stateMachine(sm)
        }
    }

    /// New state with its own NodeId and the next free StateNumber.
    func addState(to sm: EditableStateMachine) {
        edit(String(localized: "Add State")) { project in
            let used = Set(sm.states.map(\.name))
            let number = (sm.states.map(\.stateNumber).max() ?? 0) + (sm.states.isEmpty ? 0 : 1)
            let state = EditableState(name: NodeSetNodeIds.uniqueName("State\(sm.states.count + 1)", existing: used),
                                      stateNumber: number)
            state.nodeId = project.generateNodeId()
            sm.addState(state)
        }
    }

    /// Remove a state together with the transitions that start or end in it.
    func removeState(_ state: EditableState, from sm: EditableStateMachine) {
        edit(String(localized: "Delete State")) { project in
            let removed = sm.removeState(state)
            project.removeReferences(to: Set([state.nodeId] + removed.map(\.nodeId)))
        }
    }

    /// New transition with its own NodeId; From / To preset to the first two states.
    func addTransition(to sm: EditableStateMachine) {
        edit(String(localized: "Add Transition")) { project in
            let used = Set(sm.transitions.map(\.name))
            let transition = EditableTransition(
                name: NodeSetNodeIds.uniqueName("Transition\(sm.transitions.count + 1)", existing: used),
                from: sm.states.first?.nodeId ?? "", to: sm.states.dropFirst().first?.nodeId ?? "")
            transition.nodeId = project.generateNodeId()
            transition.transitionNumber = (sm.transitions.map(\.transitionNumber).max() ?? 0) + 1
            sm.addTransition(transition)
        }
    }

    func removeTransition(_ transition: EditableTransition, from sm: EditableStateMachine) {
        edit(String(localized: "Delete Transition")) { project in
            sm.removeTransition(transition)
            project.removeReferences(to: [transition.nodeId])
        }
    }

    /// Make `state` the only initial state of its machine.
    func setInitialState(_ state: EditableState, of sm: EditableStateMachine, _ isInitial: Bool) {
        edit(String(localized: "Change Initial State")) { _ in
            if isInitial {
                for other in sm.states where other.id != state.id && other.isInitial { other.isInitial = false }
                state.isInitial = true
                sm.initialState = state.nodeId
            } else {
                state.isInitial = false
                if sm.initialState == state.nodeId { sm.initialState = "" }
            }
        }
    }

    // Create Programs

    func createProgram() {
        edit(String(localized: "Add Program")) { project in
            let program = EditableProgram(name: project.uniqueName("NewProgram"), programType: .program)
            program.nodeId = project.generateNodeId()
            project.programs.append(program)
            selectedItem = .program(program)
        }
    }

    func createFunctionBlock() {
        edit(String(localized: "Add Function Block")) { project in
            let fb = EditableProgram(name: project.uniqueName("NewFunctionBlock"), programType: .functionBlock)
            fb.nodeId = project.generateNodeId()
            project.programs.append(fb)
            selectedItem = .program(fb)
        }
    }

    func addVariable(to program: EditableProgram, input: Bool) {
        edit(String(localized: "Add Variable")) { project in
            let list = input ? program.inputVariables : program.outputVariables
            let prefix = input ? "input" : "output"
            let variable = EditableProgramVariable(
                name: NodeSetNodeIds.uniqueName("\(prefix)\(list.count + 1)", existing: Set(list.map(\.name))),
                nodeId: project.generateNodeId())
            if input { program.inputVariables.append(variable) } else { program.outputVariables.append(variable) }
        }
    }

    func removeVariable(_ variable: EditableProgramVariable, from program: EditableProgram) {
        edit(String(localized: "Delete Variable")) { project in
            program.inputVariables.removeAll { $0.id == variable.id }
            program.outputVariables.removeAll { $0.id == variable.id }
            project.removeReferences(to: [variable.nodeId])
        }
    }

    // Create Interfaces

    func createInterface() {
        edit(String(localized: "Add Interface")) { project in
            let interface = EditableInterface(name: project.uniqueName("INewInterface"))
            interface.nodeId = project.generateNodeId()
            project.interfaces.append(interface)
            selectedItem = .interface(interface)
        }
    }

    func addInterfaceProperty(to interface: EditableInterface) {
        edit(String(localized: "Add Property")) { project in
            let names = Set(interface.properties.map(\.name) + interface.methods.map(\.name))
            interface.properties.append(EditableInterfaceProperty(
                name: NodeSetNodeIds.uniqueName("Property\(interface.properties.count + 1)", existing: names),
                nodeId: project.generateNodeId()))
        }
    }

    func addInterfaceMethod(to interface: EditableInterface) {
        edit(String(localized: "Add Method")) { project in
            let names = Set(interface.properties.map(\.name) + interface.methods.map(\.name))
            interface.methods.append(EditableInterfaceMethod(
                name: NodeSetNodeIds.uniqueName("Method\(interface.methods.count + 1)", existing: names),
                nodeId: project.generateNodeId()))
        }
    }

    func removeInterfaceProperty(_ property: EditableInterfaceProperty, from interface: EditableInterface) {
        edit(String(localized: "Delete Property")) { project in
            interface.properties.removeAll { $0.id == property.id }
            project.removeReferences(to: [property.nodeId])
        }
    }

    func removeInterfaceMethod(_ method: EditableInterfaceMethod, from interface: EditableInterface) {
        edit(String(localized: "Delete Method")) { project in
            interface.methods.removeAll { $0.id == method.id }
            project.removeReferences(to: [method.nodeId])
        }
    }

    // Create Instances

    func createObject() {
        edit(String(localized: "Add Object")) { project in
            let obj = newNode(project, base: "NewObject", nodeClass: .object)
            obj.setTypeDefinition("i=58") // BaseObjectType
            project.objects.append(obj)
            selectedItem = .object(obj)
        }
    }

    func createVariable() {
        edit(String(localized: "Add Variable")) { project in
            let variable = newNode(project, base: "NewVariable", nodeClass: .variable)
            variable.dataType = "String"
            variable.accessLevel = 3 // Read + Write
            variable.userAccessLevel = 3
            variable.valueRank = -1
            variable.setTypeDefinition("i=63") // BaseDataVariableType
            project.variables.append(variable)
            selectedItem = .variable(variable)
        }
    }

    /// Kinds of children "Add Component" creates.
    enum ChildKind: String, CaseIterable, Identifiable {
        case variable, property, object, method
        var id: String { rawValue }

        var label: LocalizedStringKey {
            switch self {
            case .variable: return "Variable"
            case .property: return "Property"
            case .object: return "Object"
            case .method: return "Method"
            }
        }
    }

    /// Create a child of `parent` (type or instance): HasComponent /
    /// HasProperty from the parent, ModellingRule Mandatory when the parent
    /// is a type (instance declaration). The child is selected.
    @discardableResult
    func addChild(to parent: EditableNode, kind: ChildKind) -> EditableNode? {
        edit(String(localized: "Add Component")) { project in
            let isType = parent.nodeClass == .objectType || parent.nodeClass == .variableType
            let child: EditableNode
            let referenceType: String
            switch kind {
            case .variable:
                child = newNode(project, base: "Variable", nodeClass: .variable)
                child.dataType = "Double"
                child.accessLevel = 3
                child.userAccessLevel = 3
                child.setTypeDefinition("i=63") // BaseDataVariableType
                referenceType = "HasComponent"
            case .property:
                child = newNode(project, base: "Property", nodeClass: .variable)
                child.dataType = "String"
                child.setTypeDefinition("i=68") // PropertyType
                referenceType = "HasProperty"
            case .object:
                child = newNode(project, base: "Object", nodeClass: .object)
                child.setTypeDefinition("i=58")
                referenceType = "HasComponent"
            case .method:
                child = newNode(project, base: "Method", nodeClass: .method)
                referenceType = "HasComponent"
            }
            child.parentNodeId = parent.nodeId
            child.references.append(EditableReference(referenceType: referenceType, isForward: false,
                                                      targetNodeId: parent.nodeId))
            if isType { child.modellingRule = .mandatory }
            project.append(child)
            selectedItem = item(for: child)
            return child
        } ?? nil
    }

    /// Create an object of `type` with copies of the type's mandatory
    /// children (recursively, supertypes of the project included). The
    /// copies get fresh NodeIds and no ModellingRule.
    @discardableResult
    func instantiate(_ type: EditableNode) -> EditableNode? {
        edit(String(localized: "Create Instance")) { project in
            let aliases = project.aliasMap
            let typeName = Self.browseNameText(type)
            let base = typeName.hasSuffix("Type") && typeName.count > 4 ? String(typeName.dropLast(4)) : "\(typeName)Instance"
            let instance = newNode(project, base: base, nodeClass: .object)
            instance.setTypeDefinition(type.nodeId, aliases: aliases)
            project.objects.append(instance)
            copyMandatoryChildren(of: type, to: instance, in: project, aliases: aliases, visited: [type.nodeId])
            selectedItem = .object(instance)
            return instance
        } ?? nil
    }

    private func copyMandatoryChildren(of type: EditableNode, to instance: EditableNode, in project: NodeSetProject,
                                       aliases: [String: String], visited: Set<String>) {
        // The supertype chain inside the project contributes its children too.
        let supertype = type.supertypeId(aliases: aliases)
        if !supertype.isEmpty, !visited.contains(supertype),
           let superNode = project.objectTypes.first(where: { $0.nodeId == supertype }) {
            copyMandatoryChildren(of: superNode, to: instance, in: project, aliases: aliases,
                                  visited: visited.union([supertype]))
        }
        for declaration in children(of: type, in: project, aliases: aliases)
        where declaration.modellingRule == .mandatory && !visited.contains(declaration.nodeId) {
            // An override in a subtype replaces the supertype's child.
            let local = NodeSetXML.localBrowseName(declaration.browseName)
            guard !children(of: instance, in: project, aliases: aliases)
                .contains(where: { NodeSetXML.localBrowseName($0.browseName) == local }) else { continue }
            let copy = declaration.duplicate()
            copy.nodeId = project.generateNodeId()
            copy.modellingRule = nil
            copy.parentNodeId = instance.nodeId
            let placement = declaration.references.first {
                !$0.isForward && NodeSetNodeIds.same($0.targetNodeId, type.nodeId)
            }?.referenceType ?? (declaration.nodeClass == .variable && declaration.typeDefinitionId(aliases: aliases) == "i=68"
                                 ? "HasProperty" : "HasComponent")
            copy.references = [EditableReference(referenceType: placement, isForward: false, targetNodeId: instance.nodeId)]
            let typeDefinition = declaration.typeDefinitionId(aliases: aliases)
            if !typeDefinition.isEmpty { copy.setTypeDefinition(typeDefinition) }
            project.append(copy)
            copyMandatoryChildren(of: declaration, to: copy, in: project, aliases: aliases,
                                  visited: visited.union([declaration.nodeId]))
        }
    }

    /// Nodes of the project placed under `parent` (forward Aggregates from
    /// the parent, inverse ones on the child, or ParentNodeId).
    func children(of parent: EditableNode, in project: NodeSetProject? = nil,
                  aliases: [String: String]? = nil) -> [EditableNode] {
        guard let project = project ?? currentProject else { return [] }
        let aliases = aliases ?? project.aliasMap
        func owning(_ referenceType: String) -> Bool {
            NodeSetStandardIds.referenceNumericId(referenceType, aliases: aliases)
                .map { NodeSetStandardIds.aggregatesReferenceIds.contains($0) } == true
        }
        let forwardTargets = Set(parent.references.filter { $0.isForward && owning($0.referenceType) }.map(\.targetNodeId))
        return project.allGenericNodes.filter { node in
            node.id != parent.id && (forwardTargets.contains(node.nodeId) || node.parentNodeId == parent.nodeId
                || node.references.contains { !$0.isForward && $0.targetNodeId == parent.nodeId && owning($0.referenceType) })
        }
    }

    private static func browseNameText(_ node: EditableNode) -> String {
        let local = NodeSetXML.localBrowseName(node.browseName)
        return local.isEmpty ? EditableNode.browseNameText(node.displayName) : local
    }

    // Types and type definitions

    /// Change the supertype (inverse HasSubtype) of a type node.
    func setSupertype(of node: EditableNode, to nodeId: String) {
        guard node.supertypeId(aliases: currentProject?.aliasMap ?? [:]) != nodeId else { return }
        edit(String(localized: "Change Supertype")) { project in
            node.setSupertype(nodeId, aliases: project.aliasMap)
        }
    }

    /// Change the type definition (HasTypeDefinition) of an instance.
    func setTypeDefinition(of node: EditableNode, to nodeId: String) {
        guard node.typeDefinitionId(aliases: currentProject?.aliasMap ?? [:]) != nodeId else { return }
        edit(String(localized: "Change Type")) { project in
            node.setTypeDefinition(nodeId, aliases: project.aliasMap)
        }
    }

    /// Change the DisplayName; the BrowseName follows while it is derived.
    func rename(_ node: EditableNode, to displayName: String) {
        node.rename(displayName: displayName)
    }

    /// Change a NodeId and every use of it in the project. Refused for an
    /// empty, malformed or already used NodeId (the message is shown).
    @discardableResult
    func renameNodeId(from old: String, to new: String) -> Bool {
        let trimmed = new.trimmingCharacters(in: .whitespaces)
        guard trimmed != old else { return true }
        guard let project = currentProject else { return false }
        guard NodeSetStandardIds.isNodeId(trimmed) else {
            errorMessage = String(localized: "\(trimmed) is not a valid NodeId (expected ns=N;i=…, s=…, g=… or b=…).")
            showError = true
            return false
        }
        guard !project.allNodeIdsIncludingNested.contains(trimmed) else {
            errorMessage = String(localized: "The NodeId \(trimmed) is already used.")
            showError = true
            return false
        }
        edit(String(localized: "Change NodeId")) { $0.renameNodeId(from: old, to: trimmed) }
        return true
    }

    /// Project ObjectTypes plus ObjectTypes of loaded specifications, for pickers.
    var objectTypeChoices: [(nodeId: String, label: String)] { choices.objectTypes }

    /// Project and specification ReferenceTypes, for the reference type menu.
    var referenceTypeChoices: [(nodeId: String, label: String)] { choices.referenceTypes }

    /// Project and specification DataTypes, for the data type menu.
    var dataTypeChoices: [(nodeId: String, label: String)] { choices.dataTypes }

    /// Picker entries, rebuilt with the label index (not per row and render:
    /// specification catalogs can hold thousands of nodes).
    struct TypeChoices: Equatable {
        struct Entry: Equatable {
            let nodeId: String
            let label: String
        }
        var objectTypes: [(nodeId: String, label: String)] { objectTypeEntries.map { ($0.nodeId, $0.label) } }
        var referenceTypes: [(nodeId: String, label: String)] { referenceTypeEntries.map { ($0.nodeId, $0.label) } }
        var dataTypes: [(nodeId: String, label: String)] { dataTypeEntries.map { ($0.nodeId, $0.label) } }
        var objectTypeEntries: [Entry] = []
        var referenceTypeEntries: [Entry] = []
        var dataTypeEntries: [Entry] = []
    }

    private(set) var choices = TypeChoices()

    private func makeChoices(_ project: NodeSetProject?) -> TypeChoices {
        guard let project else { return TypeChoices() }
        typealias Entry = TypeChoices.Entry
        func name(_ node: EditableNode) -> String { node.displayName.isEmpty ? node.browseName : node.displayName }
        func name(_ entry: NodeSetProjectDependency.CatalogEntry) -> String {
            entry.displayName.isEmpty ? NodeSetXML.localBrowseName(entry.browseName) : entry.displayName
        }
        let catalog = project.catalog
        var result = TypeChoices()
        result.objectTypeEntries = project.objectTypes.map { Entry(nodeId: $0.nodeId, label: name($0)) }
            + catalog.filter { $0.nodeClass == .objectType }.map { Entry(nodeId: $0.nodeId, label: name($0)) }
        result.referenceTypeEntries = project.referenceTypes.map { Entry(nodeId: $0.nodeId, label: name($0)) }
            + catalog.filter { $0.nodeClass == .referenceType }.map { Entry(nodeId: $0.nodeId, label: name($0)) }
        result.dataTypeEntries = project.dataTypes.map { Entry(nodeId: $0.nodeId, label: name($0)) }
            + project.structures.map { Entry(nodeId: $0.nodeId, label: $0.name) }
            + (project.enumerations + project.optionSets).map { Entry(nodeId: $0.nodeId, label: $0.name) }
            + catalog.filter { $0.nodeClass == .dataType }.map { Entry(nodeId: $0.nodeId, label: name($0)) }
        return result
    }

    // Reference Management

    func addReference(to node: EditableNode) {
        edit(String(localized: "Add Reference")) { _ in
            node.addReference(EditableReference())
        }
    }

    func deleteReference(_ ref: EditableReference, from node: EditableNode) {
        edit(String(localized: "Delete Reference")) { _ in
            node.removeReference(ref)
        }
    }

    // Delete / Duplicate

    /// The selectable item for an element / node object of the project.
    func item(withId id: UUID) -> SelectedItem? {
        guard let project = currentProject else { return nil }
        if let n = project.objectTypes.first(where: { $0.id == id }) { return .objectType(n) }
        if let n = project.variableTypes.first(where: { $0.id == id }) { return .variableType(n) }
        if let n = project.referenceTypes.first(where: { $0.id == id }) { return .dataType(n) }
        if let n = project.dataTypes.first(where: { $0.id == id }) { return .dataType(n) }
        if let s = project.structures.first(where: { $0.id == id }) { return .structure(s) }
        if let e = (project.enumerations + project.optionSets).first(where: { $0.id == id }) { return .enumeration(e) }
        if let n = project.methods.first(where: { $0.id == id }) { return .method(n) }
        if let e = project.eventTypes.first(where: { $0.id == id }) { return .eventType(e) }
        if let a = project.alarmTypes.first(where: { $0.id == id }) { return .alarmType(a) }
        if let s = project.stateMachines.first(where: { $0.id == id }) { return .stateMachine(s) }
        if let p = project.programs.first(where: { $0.id == id }) { return .program(p) }
        if let i = project.interfaces.first(where: { $0.id == id }) { return .interface(i) }
        if let n = project.objects.first(where: { $0.id == id }) { return .object(n) }
        if let n = project.variables.first(where: { $0.id == id }) { return .variable(n) }
        return nil
    }

    func item(for node: EditableNode) -> SelectedItem? {
        item(withId: node.id)
    }

    /// Select whatever has (or contains) `nodeId`: a node, an element, or the
    /// element owning a state, transition or member. False when not found.
    @discardableResult
    func select(nodeId: String) -> Bool {
        guard let project = currentProject, !nodeId.isEmpty else { return false }
        if let node = project.genericNode(withId: nodeId), let item = item(for: node) {
            selectedItem = item
            return true
        }
        let owners: [(UUID, [String])] =
            project.structures.map { ($0.id, [$0.nodeId]) }
            + (project.enumerations + project.optionSets).map { ($0.id, [$0.nodeId]) }
            + project.eventTypes.map { ($0.id, [$0.nodeId] + $0.properties.map(\.nodeId)) }
            + project.alarmTypes.map { ($0.id, [$0.nodeId] + $0.properties.map(\.nodeId)) }
            + project.stateMachines.map { ($0.id, [$0.nodeId] + $0.states.map(\.nodeId) + $0.transitions.map(\.nodeId)) }
            + project.programs.map { ($0.id, [$0.nodeId] + ($0.inputVariables + $0.outputVariables).map(\.nodeId)) }
            + project.interfaces.map { ($0.id, [$0.nodeId] + $0.properties.map(\.nodeId) + $0.methods.map(\.nodeId)) }
        // Lowered children (derived NodeIds) belong to the element whose
        // NodeId they start with.
        if let owner = owners.first(where: { $0.1.contains(nodeId) })
            ?? owners.first(where: { $0.1.contains { !$0.isEmpty && nodeId.hasPrefix(NodeSetExporter.derivedNodeId(for: $0, suffix: "")) } }),
           let item = item(withId: owner.0) {
            selectedItem = item
            return true
        }
        return false
    }

    /// Delete an element or node. Plain nodes take the children they own
    /// along (as in the classic editor); references to the removed NodeIds
    /// are removed from the remaining nodes. One undo step.
    func delete(_ item: SelectedItem) {
        edit(String(localized: "Delete \(item.displayName)")) { project in
            var removedIds: Set<String> = [item.nodeId]
            switch item {
            case .objectType(let n), .variableType(let n), .dataType(let n), .method(let n), .object(let n), .variable(let n):
                let scratch = EditableNodeSet(name: project.name, namespaceUri: project.namespaceUri, version: project.version)
                scratch.aliases = project.aliases
                scratch.nodes = project.allGenericNodes
                let removed = Set(([n] + scratch.descendants(of: [n])).map(\.id))
                removedIds.formUnion(project.allGenericNodes.filter { removed.contains($0.id) }.map(\.nodeId))
                project.objectTypes.removeAll { removed.contains($0.id) }
                project.variableTypes.removeAll { removed.contains($0.id) }
                project.referenceTypes.removeAll { removed.contains($0.id) }
                project.dataTypes.removeAll { removed.contains($0.id) }
                project.methods.removeAll { removed.contains($0.id) }
                project.objects.removeAll { removed.contains($0.id) }
                project.variables.removeAll { removed.contains($0.id) }
            case .structure(let s):
                project.structures.removeAll { $0.id == s.id }
            case .enumeration(let e):
                project.enumerations.removeAll { $0.id == e.id }
                project.optionSets.removeAll { $0.id == e.id }
            case .eventType(let e):
                removedIds.formUnion(e.properties.map(\.nodeId))
                project.eventTypes.removeAll { $0.id == e.id }
            case .alarmType(let a):
                removedIds.formUnion(a.properties.map(\.nodeId))
                project.alarmTypes.removeAll { $0.id == a.id }
            case .stateMachine(let sm):
                removedIds.formUnion(sm.states.map(\.nodeId) + sm.transitions.map(\.nodeId))
                project.stateMachines.removeAll { $0.id == sm.id }
            case .program(let p):
                removedIds.formUnion((p.inputVariables + p.outputVariables).map(\.nodeId))
                project.programs.removeAll { $0.id == p.id }
            case .interface(let i):
                removedIds.formUnion(i.properties.map(\.nodeId) + i.methods.map(\.nodeId))
                project.interfaces.removeAll { $0.id == i.id }
            }
            project.removeReferences(to: removedIds.filter { !$0.isEmpty })
            if selectedItem?.id == item.id { selectedItem = nil }
        }
    }

    /// Nodes deleted together with `item` (owned children), for the confirmation.
    func dependentCount(of item: SelectedItem) -> Int {
        guard let project = currentProject else { return 0 }
        switch item {
        case .objectType(let n), .variableType(let n), .dataType(let n), .method(let n), .object(let n), .variable(let n):
            let scratch = EditableNodeSet()
            scratch.aliases = project.aliases
            scratch.nodes = project.allGenericNodes
            return scratch.descendants(of: [n]).count
        default:
            return 0
        }
    }

    /// Duplicate an element or node with fresh NodeIds (also of states,
    /// transitions and members); the copy is selected.
    func duplicate(_ item: SelectedItem) {
        edit(String(localized: "Duplicate \(item.displayName)")) { project in
            @MainActor func fresh(_ nodeId: String) -> String { nodeId.isEmpty ? "" : project.generateNodeId() }
            @MainActor func copyName(_ name: String) -> String { project.uniqueName("\(name)_Copy") }
            switch item {
            case .objectType(let n), .variableType(let n), .dataType(let n), .method(let n), .object(let n), .variable(let n):
                let scratch = EditableNodeSet(name: project.name, namespaceUri: project.namespaceUri, version: project.version)
                scratch.modelNamespaceIndex = project.modelNamespaceIndex
                scratch.aliases = project.aliases
                scratch.nodes = project.allGenericNodes
                let before = Set(scratch.nodes.map(\.id))
                // Keep the scratch generator above all project ids (elements included).
                for id in project.allNodeIdsIncludingNested { scratch.noteAssignedNodeId(id) }
                let root = scratch.duplicateNode(n)
                for copy in scratch.nodes where !before.contains(copy.id) { project.append(copy) }
                project.reseedNodeIdCounter()
                selectedItem = self.item(for: root)
            case .structure(let s):
                var state = s.snapshot
                state.id = UUID(); state.name = copyName(s.name); state.nodeId = project.generateNodeId()
                state.fields = state.fields.map { var f = $0; f.id = UUID(); return f }
                let copy = EditableStructuredDataType(id: state.id)
                copy.apply(state)
                project.structures.append(copy)
                selectedItem = .structure(copy)
            case .enumeration(let e):
                var state = e.snapshot
                state.id = UUID(); state.name = copyName(e.name); state.nodeId = project.generateNodeId()
                state.values = state.values.map { var v = $0; v.id = UUID(); return v }
                let copy = EditableEnumeration(id: state.id, isOptionSet: e.isOptionSet)
                copy.apply(state)
                if e.isOptionSet { project.optionSets.append(copy) } else { project.enumerations.append(copy) }
                selectedItem = .enumeration(copy)
            case .eventType(let e):
                var state = e.snapshot
                state.id = UUID(); state.name = copyName(e.name); state.nodeId = project.generateNodeId()
                state.properties = state.properties.map { var p = $0; p.id = UUID(); p.nodeId = fresh(p.nodeId); return p }
                let copy = EditableEventType(id: state.id)
                copy.apply(state)
                project.eventTypes.append(copy)
                selectedItem = .eventType(copy)
            case .alarmType(let a):
                var state = a.snapshot
                state.id = UUID(); state.name = copyName(a.name); state.nodeId = project.generateNodeId()
                state.properties = state.properties.map { var p = $0; p.id = UUID(); p.nodeId = fresh(p.nodeId); return p }
                let copy = EditableAlarmType(id: state.id)
                copy.apply(state)
                project.alarmTypes.append(copy)
                selectedItem = .alarmType(copy)
            case .stateMachine(let sm):
                var state = sm.snapshot
                state.id = UUID(); state.name = copyName(sm.name); state.nodeId = project.generateNodeId()
                var idMap: [String: String] = [:]
                state.states = state.states.map { s in
                    var s = s
                    s.id = UUID()
                    let newId = fresh(s.nodeId)
                    if !s.nodeId.isEmpty { idMap[s.nodeId] = newId }
                    s.nodeId = newId
                    return s
                }
                state.transitions = state.transitions.map { t in
                    var t = t
                    t.id = UUID(); t.nodeId = fresh(t.nodeId)
                    t.fromState = idMap[t.fromState] ?? t.fromState
                    t.toState = idMap[t.toState] ?? t.toState
                    return t
                }
                state.initialState = idMap[state.initialState] ?? state.initialState
                let copy = EditableStateMachine(id: state.id)
                copy.apply(state)
                project.stateMachines.append(copy)
                selectedItem = .stateMachine(copy)
            case .program(let p):
                var state = p.snapshot
                state.id = UUID(); state.name = copyName(p.name); state.nodeId = project.generateNodeId()
                @MainActor func copyVariables(_ list: [ProgramVariableSnapshot]) -> [ProgramVariableSnapshot] {
                    list.map { var v = $0; v.id = UUID(); v.nodeId = fresh(v.nodeId); return v }
                }
                state.inputVariables = copyVariables(state.inputVariables)
                state.outputVariables = copyVariables(state.outputVariables)
                state.inOutVariables = copyVariables(state.inOutVariables)
                state.localVariables = copyVariables(state.localVariables)
                let copy = EditableProgram(id: state.id)
                copy.apply(state)
                project.programs.append(copy)
                selectedItem = .program(copy)
            case .interface(let i):
                var state = i.snapshot
                state.id = UUID(); state.name = copyName(i.name); state.nodeId = project.generateNodeId()
                state.properties = state.properties.map { var p = $0; p.id = UUID(); p.nodeId = fresh(p.nodeId); return p }
                state.methods = state.methods.map { m in
                    var m = m
                    m.id = UUID(); m.nodeId = fresh(m.nodeId)
                    m.inputArguments = m.inputArguments.map { var a = $0; a.id = UUID(); return a }
                    m.outputArguments = m.outputArguments.map { var a = $0; a.id = UUID(); return a }
                    return m
                }
                let copy = EditableInterface(id: state.id)
                copy.apply(state)
                project.interfaces.append(copy)
                selectedItem = .interface(copy)
            }
        }
    }

    func deleteSelected() {
        if let item = selectedItem { delete(item) }
    }

    func duplicateSelected() {
        if let item = selectedItem { duplicate(item) }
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

        var issue: NodeSetExportResult.ExportWarning {
            let level: NodeSetExportResult.ExportWarning.Severity
            switch severity {
            case .error: level = .error
            case .warning: level = .warning
            case .info: level = .info
            }
            return NodeSetExportResult.ExportWarning(nodeId: nodeId, field: field, message: message, severity: level)
        }
    }

    /// Checks of the modeled elements plus the export checks on the lowered
    /// NodeSet (duplicate NodeIds, namespaces, names, dangling references, …).
    func validate() -> Bool {
        validationErrors = []
        guard let project = currentProject else { return true }

        var issues = project.modelIssues()
        let reported = Set(issues.map { "\($0.nodeId ?? "")|\($0.field)" })
        issues += NodeSetValidator.validate(project.toEditableNodeSet(embeddingModel: false).snapshot())
            .filter { !reported.contains("\($0.nodeId ?? "")|\($0.field)") }
        validationErrors = issues.map {
            ValidationError(nodeId: $0.nodeId, field: $0.field, message: $0.message,
                            severity: ValidationError.Severity($0.severity))
        }
        return validationErrors.filter { $0.severity == .error }.isEmpty
    }

    // Export

    /// Export off the main actor; the result carries the validation findings.
    func exportToXML(embeddingModel: Bool = true) async throws -> NodeSetExportResult? {
        guard let project = currentProject else { return nil }
        return try await project.toEditableNodeSet(embeddingModel: embeddingModel).exportInBackground()
    }

    func exportDocumentation() {
        guard let project = currentProject else { return }

        // Build into a line buffer and join once — `doc += …` in nested loops
        // reallocates the backing storage repeatedly (O(n²) for large models).
        var lines: [String] = []
        lines.reserveCapacity(project.objectTypes.count * 5
                              + project.structures.count * 6
                              + project.enumerations.count * 6 + 16)

        lines.append("# \(project.name) Information Model\n")
        lines.append("**Namespace URI:** \(project.namespaceUri)")
        lines.append("**Version:** \(project.version)\n")

        lines.append("## Object Types (\(project.objectTypes.count))\n")
        for type in project.objectTypes {
            lines.append("### \(type.displayName)")
            lines.append("- NodeId: `\(type.nodeId)`")
            lines.append("- BrowseName: `\(type.browseName)`")
            if !type.nodeDescription.isEmpty {
                lines.append("- Description: \(type.nodeDescription)")
            }
            lines.append("")
        }

        lines.append("## Data Types (\(project.structures.count + project.enumerations.count))\n")
        for structure in project.structures {
            lines.append("### \(structure.name) (Structure)")
            lines.append("| Field | Type | Optional |")
            lines.append("|-------|------|----------|")
            for field in structure.fields {
                lines.append("| \(field.name) | \(field.dataType) | \(field.isOptional ? "Yes" : "No") |")
            }
            lines.append("")
        }

        for enumType in project.enumerations {
            lines.append("### \(enumType.name) (Enumeration)")
            lines.append("| Name | Value |")
            lines.append("|------|-------|")
            for value in enumType.values {
                lines.append("| \(value.name) | \(value.value) |")
            }
            lines.append("")
        }

        let doc = lines.joined(separator: "\n")

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "\(project.name).md"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try NodeSetDocumentGuard.write(doc, to: url)
            } catch {
                errorMessage = error.localizedDescription
                showError = true
            }
        }
    }
}
