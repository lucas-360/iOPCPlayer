//
//  NodeSetEditorViewModelTests.swift
//  OPC_playerTests
//
//  Classic NodeSet editor: unsaved changes per NodeSet, close / quit
//  questions, saving, undo of field edits, unique default names, renames,
//  access levels, wizard placement and the detail tab.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class NodeSetEditorViewModelTests: XCTestCase {

    private func makeViewModel(decision: NodeSetDiscardDecision = .cancel) -> (NodeSetEditorViewModel, [NodeSetDiscardPrompt.Reason]) {
        let vm = NodeSetEditorViewModel()
        vm.confirmDiscard = { _ in decision }
        vm.createNewNodeSet()
        return (vm, [])
    }

    private func temporaryURL() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("classic-editor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("Set.NodeSet2.xml")
    }

    // Unsaved changes per NodeSet

    func test_dirtyState_isTrackedPerNodeSet_forEveryEdit() throws {
        let (vm, _) = makeViewModel()
        let first = try XCTUnwrap(vm.selectedNodeSet)
        XCTAssertFalse(vm.isDirty(first), "A new NodeSet has nothing to lose")
        vm.createNewNodeSet()
        let second = try XCTUnwrap(vm.selectedNodeSet)

        // Edits through bindings (no view-model call) count.
        vm.createNode(ofClass: .variable)
        vm.selectedNode?.dataType = "Double"
        XCTAssertTrue(vm.isDirty(second))
        XCTAssertFalse(vm.isDirty(first), "Only the edited NodeSet is dirty")
        vm.noteSettled()
        XCTAssertTrue(vm.isMarkedDirty(second))
        XCTAssertFalse(vm.isMarkedDirty(first))
        first.namespaceUri = "urn:changed"
        XCTAssertTrue(vm.isDirty(first), "Metadata edits count as well")
    }

    func test_requestClose_asksOnlyWithUnsavedChanges() throws {
        let vm = NodeSetEditorViewModel()
        let decision = TestRef(NodeSetDiscardDecision.cancel)
        var asked = 0
        vm.confirmDiscard = { _ in asked += 1; return decision.value }
        vm.createNewNodeSet()
        let set = try XCTUnwrap(vm.selectedNodeSet)

        XCTAssertTrue(vm.requestClose(set))
        XCTAssertEqual(asked, 0)

        vm.createNewNodeSet()
        let edited = try XCTUnwrap(vm.selectedNodeSet)
        vm.createNode(ofClass: .object)
        XCTAssertFalse(vm.requestClose(edited))
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(vm.nodeSets.contains { $0 === edited }, "Cancel keeps it open")

        decision.value = .discard
        XCTAssertTrue(vm.requestClose(edited))
        XCTAssertTrue(vm.nodeSets.isEmpty)
    }

    func test_save_writesToTheFile_andClearsTheDirtyState() async throws {
        let vm = NodeSetEditorViewModel()
        let url = try temporaryURL()
        vm.chooseSaveURL = { _ in url }
        vm.confirmDiscard = { _ in .save }
        vm.createNewNodeSet()
        let set = try XCTUnwrap(vm.selectedNodeSet)
        vm.createNode(ofClass: .object)

        let saved = await vm.save(set)
        XCTAssertTrue(saved)
        XCTAssertFalse(vm.isDirty(set))
        XCTAssertEqual(vm.fileURL(of: set), url)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("NewObject"))

        vm.createNode(ofClass: .variable)
        vm.chooseSaveURL = { _ in nil }
        XCTAssertTrue(vm.prepareForTermination(), "Quit saves to the known file without a panel")
        XCTAssertFalse(vm.isDirty(set))
    }

    func test_quit_cancel_keepsTheApp() throws {
        let (vm, _) = makeViewModel(decision: .cancel)
        vm.createNode(ofClass: .object)
        XCTAssertFalse(vm.prepareForTermination())
    }

    // Undo of field edits

    func test_fieldEdits_becomeOneUndoStepPerBurst() throws {
        let (vm, _) = makeViewModel()
        vm.createNode(ofClass: .variable)
        let node = try XCTUnwrap(vm.selectedNode)
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        vm.undoManager = undoManager

        undoManager.beginUndoGrouping()
        node.dataType = "Double"
        node.value = "1.5"
        vm.noteSettled()
        undoManager.endUndoGrouping()
        XCTAssertTrue(undoManager.canUndo)

        undoManager.undo()
        XCTAssertEqual(node.dataType, "String")
        XCTAssertEqual(node.value, "")
        undoManager.redo()
        XCTAssertEqual(node.value, "1.5")
    }

    // Names

    func test_quickCreate_givesUniqueBrowseNames_thatFollowTheDisplayName() throws {
        let (vm, _) = makeViewModel()
        for _ in 0..<3 { vm.createNode(ofClass: .variable) }
        let names = vm.selectedNodeSet?.nodes.map(\.browseName) ?? []
        XCTAssertEqual(Set(names).count, 3, "\(names)")

        let node = try XCTUnwrap(vm.selectedNode)
        node.rename(displayName: "Temperature Sensor")
        XCTAssertEqual(node.browseName, "1:TemperatureSensor")

        // A BrowseName that was set on its own is kept.
        node.browseName = "1:Temp"
        node.rename(displayName: "Other")
        XCTAssertEqual(node.browseName, "1:Temp")
    }

    func test_filteredNodes_keepTheirOrderWhileRenaming() throws {
        let (vm, _) = makeViewModel()
        vm.createNode(ofClass: .object)
        vm.createNode(ofClass: .object)
        let before = vm.filteredNodes.map(\.id)
        vm.filteredNodes.last?.rename(displayName: "AAA")
        XCTAssertEqual(vm.filteredNodes.map(\.id), before)
        vm.searchText = "aaa"
        XCTAssertEqual(vm.filteredNodes.count, 1)
    }

    // NodeIds

    func test_renameNodeId_updatesReferences_andUsages() throws {
        let (vm, _) = makeViewModel()
        vm.createNode(ofClass: .objectType)
        let type = try XCTUnwrap(vm.selectedNode)
        vm.createNode(ofClass: .object)
        let object = try XCTUnwrap(vm.selectedNode)
        vm.setTypeDefinition(of: object, to: type.nodeId)
        XCTAssertEqual(vm.usages(of: type).map(\.sourceNodeId), [object.nodeId])

        XCTAssertTrue(vm.renameNodeId(of: type, to: "ns=1;s=MotorType"))
        XCTAssertEqual(object.typeDefinitionId(), "ns=1;s=MotorType")
        XCTAssertFalse(vm.renameNodeId(of: object, to: "ns=1;s=MotorType"), "Used NodeIds are refused")
        XCTAssertFalse(vm.renameNodeId(of: object, to: "ns=1;x=bad"))
        XCTAssertEqual(object.nodeId, "ns=1;i=1002")
    }

    // Access level

    func test_writeToggle_keepsUserAccessLevelConsistent() {
        let node = EditableNode(nodeId: "ns=1;i=1", browseName: "1:V", displayName: "V", nodeClass: .variable)
        node.setAccessBit(0x02, true)
        XCTAssertEqual(node.accessLevel, 3)
        XCTAssertEqual(node.userAccessLevel, 3, "UserAccessLevel follows when it mirrored AccessLevel")

        // A deliberately narrower UserAccessLevel (import) is kept, but never wider.
        node.userAccessLevel = 1
        node.setAccessBit(0x04, true)
        XCTAssertEqual(node.userAccessLevel, 1)
        node.setAccessBit(0x01, false)
        XCTAssertEqual(node.userAccessLevel, 0)
    }

    // Wizard

    func test_wizardNode_isPlacedUnderItsParent() throws {
        let (vm, _) = makeViewModel()
        vm.createNode(ofClass: .object)
        let parent = try XCTUnwrap(vm.selectedNode)

        let variable = EditableNode(nodeId: "ns=1;s=Temperature", browseName: "1:Temperature",
                                    displayName: "Temperature", nodeClass: .variable)
        vm.addNode(variable, parent: parent.nodeId, referenceType: "HasComponent")
        XCTAssertTrue(variable.references.contains { $0.referenceType == "HasComponent" && !$0.isForward && $0.targetNodeId == parent.nodeId })
        XCTAssertEqual(variable.parentNodeId, parent.nodeId)
        XCTAssertEqual(variable.typeDefinitionId(), "i=63")

        let type = EditableNode(nodeId: "ns=1;s=PumpType", browseName: "1:PumpType", displayName: "PumpType",
                                nodeClass: .objectType)
        vm.addNode(type, parent: "ns=1;i=1001")
        XCTAssertEqual(type.supertypeId(), "ns=1;i=1001")
        XCTAssertEqual(type.parentNodeId, "", "Types have no ParentNodeId")
    }

    // Detail tab

    func test_detailTab_fallsBackToPropertiesForOtherNodeClasses() {
        typealias Tab = NodeSetEditorView.DetailTab
        XCTAssertEqual(Tab.effective(.arguments, for: .object), .properties)
        XCTAssertEqual(Tab.effective(.value, for: .variable), .value)
        XCTAssertEqual(Tab.effective(.value, for: .method), .properties)
        XCTAssertEqual(Tab.effective(.references, for: .dataType), .references)
    }

    // Saving with validation errors

    /// A set whose validation finds an error (unfinished reference).
    private func brokenSet(in vm: NodeSetEditorViewModel) -> EditableNodeSet {
        let set = EditableNodeSet(name: "Broken", namespaceUri: "urn:broken", version: "1.0")
        let object = EditableNode(nodeId: "ns=1;i=1", browseName: "1:Plant", displayName: "Plant", nodeClass: .object)
        object.setTypeDefinition("i=58")
        object.references.append(EditableReference(referenceType: "HasComponent", isForward: true, targetNodeId: ""))
        set.addNode(object)
        vm.nodeSets.append(set)
        vm.selectedNodeSet = set
        return set
    }

    func test_save_withErrors_asksFirst_andCancelWritesNothing() async throws {
        let vm = NodeSetEditorViewModel()
        let url = try temporaryURL()
        vm.chooseSaveURL = { _ in url }
        var asked: [(String, [String])] = []
        vm.confirmSaveWithErrors = { name, problems in asked.append((name, problems)); return false }
        let set = brokenSet(in: vm)

        let saved = await vm.save(set)
        XCTAssertFalse(saved, "Cancel in the question stops the save")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked.first?.0, "Broken")
        XCTAssertFalse(asked.first?.1.isEmpty ?? true, "The problems are listed")
        XCTAssertNil(vm.fileURL(of: set))
    }

    func test_save_withErrors_saveAnyway_writesAndReportsTheCount() async throws {
        let vm = NodeSetEditorViewModel()
        let url = try temporaryURL()
        vm.chooseSaveURL = { _ in url }
        var problems: [String] = []
        vm.confirmSaveWithErrors = { _, list in problems = list; return true }
        let set = brokenSet(in: vm)

        let saved = await vm.saveAs(set)
        XCTAssertTrue(saved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(vm.lastSaveErrorCount, problems.count)
        XCTAssertGreaterThan(vm.lastSaveErrorCount, 0)
    }

    func test_save_ofAClosedSet_doesNotAsk() async throws {
        let vm = NodeSetEditorViewModel()
        let url = try temporaryURL()
        vm.chooseSaveURL = { _ in url }
        var asked = 0
        vm.confirmSaveWithErrors = { _, _ in asked += 1; return false }
        let set = brokenSet(in: vm)
        // Closed before the export finished: nobody is asked about it.
        vm.nodeSets.removeAll { $0 === set }

        _ = await vm.save(set)
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(vm.lastSaveErrorCount, 0, "markSaved ignores a closed set")
    }

    func test_saveToURL_doesNotAsk_andACleanSaveResetsTheCount() async throws {
        let vm = NodeSetEditorViewModel()
        var asked = 0
        vm.confirmSaveWithErrors = { _, _ in asked += 1; return false }
        let set = brokenSet(in: vm)
        let saved = await vm.save(set, to: try temporaryURL())
        XCTAssertTrue(saved, "Callers of save(to:) report the errors themselves")
        XCTAssertEqual(asked, 0)
        XCTAssertGreaterThan(vm.lastSaveErrorCount, 0)

        vm.createNewNodeSet()
        let clean = try XCTUnwrap(vm.selectedNodeSet)
        vm.createNode(ofClass: .object)
        let url = try temporaryURL()
        vm.chooseSaveURL = { _ in url }
        let cleanSaved = await vm.save(clean)
        XCTAssertTrue(cleanSaved)
        XCTAssertEqual(asked, 0, "A clean set is not asked about")
        XCTAssertEqual(vm.lastSaveErrorCount, 0)
    }

    func test_save_keepsValuesDescriptionsAndWriteMasks_whenTheExportSheetLeftThemOut() async throws {
        // The export choices live in a suite of this test, so the user's last
        // export options stay untouched.
        try await AppSettings.$store.withValue(AppSettings.Store(defaults: isolatedDefaults())) {
            var reduced = NodeSetExportConfiguration.stored
            reduced.includeValues = false
            reduced.includeDocumentation = false
            reduced.includeWriteMasks = false
            reduced.prettyPrint = false
            NodeSetExportConfiguration.stored = reduced
            XCTAssertFalse(reduced.isLossless, "A reduced export must not count as the saved document")
            XCTAssertTrue(NodeSetExportConfiguration.forSaving.isLossless)
            XCTAssertFalse(NodeSetExportConfiguration.forSaving.prettyPrint, "Formatting follows the last export")

            let vm = NodeSetEditorViewModel()
            let url = try temporaryURL()
            vm.chooseSaveURL = { _ in url }
            vm.createNewNodeSet()
            let set = try XCTUnwrap(vm.selectedNodeSet)
            vm.createNode(ofClass: .variable)
            let node = try XCTUnwrap(vm.selectedNode)
            node.dataType = "Double"
            node.value = "42.5"
            node.nodeDescription = "Kept on save"
            node.writeMask = 4
            let nodeId = node.nodeId

            let saved = await vm.save(set)
            XCTAssertTrue(saved)
            let parsed = try await NodeSetParser().parse(fileURL: url)
            let reloaded = try XCTUnwrap(parsed.nodes.first { $0.nodeId == nodeId })
            XCTAssertEqual(reloaded.value.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }, "42.5")
            XCTAssertEqual(reloaded.description, "Kept on save")
            XCTAssertEqual(reloaded.writeMask, 4)

            // Save on close or quit takes the same path.
            node.value = "7"
            XCTAssertTrue(vm.saveSynchronously(set))
            let again = try await NodeSetParser().parse(fileURL: url)
            let reloadedAgain = try XCTUnwrap(again.nodes.first { $0.nodeId == nodeId })
            XCTAssertEqual(reloadedAgain.value.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }, "7")
        }
    }

    func test_problemSummary_listsTheFirstProblemsAndCountsTheRest() {
        let problems = (1...12).map { "Problem \($0)" }
        let summary = NodeSetDocumentGuard.problemSummary(problems)
        XCTAssertTrue(summary.contains("Problem 1"))
        XCTAssertTrue(summary.contains("Problem \(NodeSetDocumentGuard.listedProblems)"))
        XCTAssertFalse(summary.contains("Problem \(NodeSetDocumentGuard.listedProblems + 1)\n"))
        XCTAssertTrue(summary.contains("\(12 - NodeSetDocumentGuard.listedProblems)"))
        let warnings = [
            NodeSetExportResult.ExportWarning(nodeId: "ns=1;i=5", message: "Bad", severity: .error),
            NodeSetExportResult.ExportWarning(nodeId: nil, message: "Model", severity: .error),
            NodeSetExportResult.ExportWarning(nodeId: "ns=1;i=6", message: "Hint", severity: .warning),
        ]
        XCTAssertEqual(NodeSetDocumentGuard.problemLines(warnings), ["ns=1;i=5: Bad", "Model"])
    }
}
