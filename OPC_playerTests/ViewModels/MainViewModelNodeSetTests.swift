//
//  MainViewModelNodeSetTests.swift
//  OPC_playerTests
//
//  File-menu NodeSet commands of MainViewModel: a cancelled New reports
//  false (no toast, no tab switch), Save As goes through the editor so the
//  document is marked saved and bound to the file.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class MainViewModelNodeSetTests: XCTestCase {

    private func makeMain(decision: NodeSetDiscardDecision) -> (MainViewModel, ProfessionalNodeSetEditorViewModel) {
        let editor = ProfessionalNodeSetEditorViewModel()
        editor.confirmDiscard = { _ in decision }
        editor.chooseSaveURL = { _ in nil }
        let classic = NodeSetEditorViewModel()
        classic.chooseSaveURL = { _ in nil }
        return (MainViewModel(nodeSetEditorVM: editor, classicNodeSetVM: classic), editor)
    }

    private func temporaryURL() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("main-nodeset-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("Plant.NodeSet2.xml")
    }

    func test_createNewNodeSet_cancelledDiscardReturnsFalse() throws {
        let (main, editor) = makeMain(decision: .cancel)
        XCTAssertTrue(main.createNewNodeSet(), "Nothing to discard yet")
        let first = try XCTUnwrap(editor.currentProject)
        editor.createObjectType()
        XCTAssertTrue(editor.isDirty)

        XCTAssertFalse(main.createNewNodeSet(), "The user cancelled the discard question")
        XCTAssertTrue(editor.currentProject === first, "The edited project stays")
    }

    func test_exportNodeSet_marksTheProjectSaved() async throws {
        let (main, editor) = makeMain(decision: .cancel)
        main.createNewNodeSet()
        editor.createObjectType()
        XCTAssertTrue(editor.isDirty)

        let url = try temporaryURL()
        let saved = await main.exportNodeSet(to: url)
        XCTAssertTrue(saved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(editor.isDirty, "Save As through the menu clears the edited state")
        XCTAssertEqual(editor.documentURL?.standardizedFileURL, url.standardizedFileURL)
    }

    func test_exportNodeSet_cleanSave_postsOneSuccessToast() async throws {
        let (main, editor) = makeMain(decision: .cancel)
        main.createNewNodeSet()
        editor.createObjectType()
        let toasts = ToastRecorder()
        let saved = await main.exportNodeSet(to: try temporaryURL())
        XCTAssertTrue(saved)
        XCTAssertEqual(toasts.types, ["success"])
    }

    func test_exportNodeSet_withErrors_postsOnlyTheEditorWarning() async throws {
        let (main, _) = makeMain(decision: .cancel)
        let classic = main.classicNodeSetVM
        let set = EditableNodeSet(name: "Broken", namespaceUri: "urn:broken", version: "1.0")
        let object = EditableNode(nodeId: "ns=1;i=1", browseName: "1:Plant", displayName: "Plant", nodeClass: .object)
        object.setTypeDefinition("i=58")
        // An unfinished reference is a validation error; the save still writes.
        object.references.append(EditableReference(referenceType: "HasComponent", isForward: true, targetNodeId: ""))
        set.addNode(object)
        classic.nodeSets.append(set)
        classic.selectedNodeSet = set

        let toasts = ToastRecorder()
        let url = try temporaryURL()
        let saved = await main.exportNodeSet(to: url)
        XCTAssertTrue(saved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(toasts.types, ["warning"], "\"Saved with errors\" without a contradicting success toast")
    }

    func test_saveCommands_withoutDocumentReturnFalse() async {
        let (main, _) = makeMain(decision: .cancel)
        let exported = await main.exportNodeSet(to: FileManager.default.temporaryDirectory.appendingPathComponent("x.xml"))
        XCTAssertFalse(exported)
        let saved = await main.saveNodeSet()
        XCTAssertFalse(saved)
    }

    func test_saveNodeSetAs_cancelledPanelReturnsFalse() async {
        let (main, editor) = makeMain(decision: .cancel)
        main.createNewNodeSet()
        editor.createObjectType()
        let saved = await main.saveNodeSetAs()
        XCTAssertFalse(saved, "chooseSaveURL returned nil: cancelled")
        XCTAssertTrue(editor.isDirty)
    }
}

/// Toast types posted while it is alive (toasts go through NotificationCenter).
@MainActor
private final class ToastRecorder {
    private let log = ToastLog()

    var types: [String] { log.types }

    init() {
        let log = log
        log.observer = NotificationCenter.default.addObserver(forName: .toastShown, object: nil, queue: nil) { note in
            guard let type = note.userInfo?["type"] as? String else { return }
            log.append(type)
        }
    }
}

private nonisolated final class ToastLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var observer: (any NSObjectProtocol)?

    var types: [String] { lock.withLock { recorded } }

    func append(_ type: String) {
        lock.withLock { recorded.append(type) }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}
