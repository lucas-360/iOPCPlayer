//
//  ProfessionalNodeSetEditorViewModelTests.swift
//  OPC_playerTests
//
//  Professional NodeSet editor: document semantics (unsaved changes, the
//  discard question, Open vs. Import into Project, Save), lossless save and
//  reopen, export of all modeled elements, type pickers, delete / duplicate,
//  companion specifications and undo.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class ProfessionalNodeSetEditorViewModelTests: XCTestCase {

    // Helpers

    private func makeViewModel(decision: NodeSetDiscardDecision = .cancel) -> (ProfessionalNodeSetEditorViewModel, Prompts) {
        let vm = ProfessionalNodeSetEditorViewModel()
        let prompts = Prompts(decision: decision)
        vm.confirmDiscard = { prompt in
            prompts.asked.append(prompt)
            return prompts.decision
        }
        vm.chooseSaveURL = { _ in prompts.saveURL }
        vm.createProject(name: "Plant", namespaceUri: "urn:plant", version: "1.0.0")
        return (vm, prompts)
    }

    /// Records the discard questions; answers with `decision`.
    private final class Prompts {
        var decision: NodeSetDiscardDecision
        var asked: [NodeSetDiscardPrompt] = []
        var saveURL: URL?
        init(decision: NodeSetDiscardDecision) { self.decision = decision }
    }

    private func temporaryURL(_ name: String = "Project.NodeSet2.xml") throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pro-editor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent(name)
    }

    private func write(_ xml: String, name: String) throws -> URL {
        let url = try temporaryURL(name)
        try xml.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func exportedNodes(_ vm: ProfessionalNodeSetEditorViewModel) async throws -> [NodeSetParser.UANode] {
        let xml = try XCTUnwrap(vm.currentProject).toEditableNodeSet().exportToXML()
        return try await NodeSetParser().parse(xmlString: xml).nodes
    }

    private func reference(_ node: NodeSetParser.UANode?, _ type: String, forward: Bool) -> String? {
        node?.references.first { $0.referenceType == type && $0.isForward == forward }?.targetNodeId
    }

    private static let otherXML = """
    <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd">
      <NamespaceUris><Uri>urn:other</Uri></NamespaceUris>
      <Models><Model ModelUri="urn:other" Version="2.0" /></Models>
      <UAObject NodeId="ns=1;i=5000" BrowseName="1:Other"><DisplayName>Other</DisplayName></UAObject>
      <UAObject NodeId="ns=1;i=5001" BrowseName="1:Second"><DisplayName>Second</DisplayName></UAObject>
    </UANodeSet>
    """

    // Document semantics

    func test_newProject_isClean_andEditsMakeItDirty() throws {
        let (vm, _) = makeViewModel()
        XCTAssertFalse(vm.isDirty, "A new, untouched project has nothing to lose")
        vm.createObjectType()
        XCTAssertTrue(vm.isDirty)
        XCTAssertTrue(vm.hasUnsavedChanges)

        // A plain field edit (no view-model call) counts as well.
        let project = try XCTUnwrap(vm.currentProject)
        vm.adopt(project)
        XCTAssertFalse(vm.isDirty)
        project.objectTypes.first?.nodeDescription = "Edited in a text field"
        XCTAssertTrue(vm.isDirty)
        vm.noteSettled()
        XCTAssertTrue(vm.hasUnsavedChanges)
    }

    func test_newProject_asksBeforeDiscarding_andCancelKeepsTheProject() {
        let (vm, prompts) = makeViewModel(decision: .cancel)
        vm.createObjectType()
        let original = vm.currentProject

        XCTAssertFalse(vm.createProject(name: "Other", namespaceUri: "urn:other", version: "1"))
        XCTAssertEqual(prompts.asked.map(\.reason), [.newDocument])
        XCTAssertTrue(vm.currentProject === original, "Cancel keeps the unsaved project")

        prompts.decision = .discard
        XCTAssertTrue(vm.createProject(name: "Other", namespaceUri: "urn:other", version: "1"))
        XCTAssertFalse(vm.currentProject === original)
        XCTAssertNil(vm.selectedItem, "The old project's selection is gone")
        XCTAssertTrue(vm.validationErrors.isEmpty)
        XCTAssertFalse(vm.isDirty)
    }

    func test_saveFromPrompt_writesTheFile_andContinues() throws {
        let (vm, prompts) = makeViewModel(decision: .save)
        prompts.saveURL = try temporaryURL()
        vm.createStructure()

        XCTAssertTrue(vm.prepareForTermination(), "Saved, so quitting may proceed")
        XCTAssertEqual(prompts.asked.map(\.reason), [.quit])
        XCTAssertFalse(vm.isDirty)
        XCTAssertEqual(vm.documentURL, prompts.saveURL)
        let xml = try String(contentsOf: try XCTUnwrap(prompts.saveURL), encoding: .utf8)
        XCTAssertTrue(xml.contains("NewStructure"))

        prompts.saveURL = nil
        vm.createEnumeration()
        // Cmd+S writes to the document's file without asking.
        XCTAssertTrue(vm.saveSynchronously())
        XCTAssertFalse(vm.isDirty)
    }

    func test_quit_withoutChanges_doesNotAsk() {
        let (vm, prompts) = makeViewModel(decision: .cancel)
        XCTAssertTrue(vm.prepareForTermination())
        XCTAssertTrue(prompts.asked.isEmpty)
    }

    func test_open_replacesTheProject_andImportIntoProjectMerges() async throws {
        let (vm, _) = makeViewModel(decision: .discard)
        vm.createObject()
        let url = try write(Self.otherXML, name: "Other.NodeSet2.xml")

        let merged = await vm.importIntoProject(from: url)
        XCTAssertEqual(merged?.added, 2)
        XCTAssertEqual(merged?.skipped, 0)
        XCTAssertEqual(vm.currentProject?.objects.count, 3, "Import into Project keeps the own nodes")
        XCTAssertNil(vm.documentURL, "A merged model must not overwrite one of its sources on Cmd+S")

        let again = await vm.importIntoProject(from: url)
        XCTAssertEqual(again?.skipped, 2, "Existing NodeIds are reported, not silently dropped")
        XCTAssertEqual(again?.skippedNodeIds.count, 2)

        // File ▸ Open replaces (after the discard question).
        let opened = await vm.importNodeSet(from: url)
        XCTAssertTrue(opened)
        XCTAssertEqual(vm.currentProject?.objects.map(\.displayName).sorted(), ["Other", "Second"])
        XCTAssertEqual(vm.documentURL, url)
        XCTAssertFalse(vm.isDirty)
    }

    func test_open_isCancelledByTheDiscardQuestion() async throws {
        let (vm, prompts) = makeViewModel(decision: .cancel)
        vm.createObject()
        let url = try write(Self.otherXML, name: "Other.NodeSet2.xml")
        let opened = await vm.openNodeSet(from: url)
        XCTAssertFalse(opened)
        XCTAssertEqual(prompts.asked.map(\.reason), [.open])
        XCTAssertEqual(vm.currentProject?.objects.count, 1)
    }

    // Lossless save and reopen

    private func buildRichProject(_ vm: ProfessionalNodeSetEditorViewModel) throws -> NodeSetProject {
        let project = try XCTUnwrap(vm.currentProject)
        vm.createObjectType()
        vm.createStructure()
        let structure = try XCTUnwrap(project.structures.first)
        structure.name = "Measurement"
        structure.addField(EditableStructureField(name: "Value", dataType: "Double"))
        structure.addField(EditableStructureField(name: "Unit", dataType: "String", isOptional: true))
        vm.createStructure()
        let union = try XCTUnwrap(project.structures.last)
        union.name = "Choice"
        union.isUnion = true
        union.addField(EditableStructureField(name: "Number", dataType: "Int32"))
        vm.createEnumeration()
        project.enumerations.first?.addValue(EditableEnumValue(name: "Off", value: 0))
        vm.createOptionSet()
        vm.createEventType()
        let event = try XCTUnwrap(project.eventTypes.first)
        event.name = "MotorOverheatEventType"
        event.baseEventType = "ProgressEventType"
        vm.addProperty(event: event)
        vm.createAlarmType()
        let alarm = try XCTUnwrap(project.alarmTypes.first)
        alarm.name = "PressureAlarm"
        alarm.baseAlarmType = .exclusiveLimitAlarmType
        alarm.highHighLimit = 95
        alarm.confirmRequired = true
        vm.createStateMachine()
        project.stateMachines.first?.name = "PumpStates"
        vm.createProgram()
        let program = try XCTUnwrap(project.programs.first)
        vm.addVariable(to: program, input: true)
        vm.createInterface()
        let interface = try XCTUnwrap(project.interfaces.first)
        vm.addInterfaceProperty(to: interface)
        vm.addInterfaceMethod(to: interface)
        interface.methods.first?.inputArguments.append(EditableMethodArgument(name: "Speed", dataType: "Double"))
        vm.createObject()
        return project
    }

    func test_saveAndReopen_isLossless() async throws {
        let (vm, _) = makeViewModel()
        let project = try buildRichProject(vm)
        XCTAssertTrue(vm.validate(), "The lowered model is valid: \(vm.validationErrors.filter { $0.severity == .error }.map(\.message))")
        XCTAssertTrue(vm.validationErrors.filter { $0.severity == .warning }.isEmpty,
                      "\(vm.validationErrors.filter { $0.severity == .warning }.map(\.message))")
        let before = project.modelSnapshot()
        let genericCount = project.allGenericNodes.count
        let url = try temporaryURL()

        let saved = await vm.save(to: url)
        XCTAssertTrue(saved)
        XCTAssertFalse(vm.isDirty)

        let reopened = ProfessionalNodeSetEditorViewModel()
        let opened = await reopened.openNodeSet(from: url)
        XCTAssertTrue(opened)
        let restored = try XCTUnwrap(reopened.currentProject)
        var after = restored.modelSnapshot()
        after.exportedNodes = before.exportedNodes
        XCTAssertEqual(after, before, "Structures, enums, events, alarms, state machines, programs and interfaces come back")
        XCTAssertEqual(restored.allGenericNodes.count, genericCount, "Lowered nodes are not duplicated as plain nodes")
        XCTAssertTrue(restored.openWarnings.isEmpty)

        // Re-export: same nodes, no duplicate NodeIds.
        let first = project.toEditableNodeSet(embeddingModel: false).nodes.map(\.nodeId).sorted()
        let second = restored.toEditableNodeSet(embeddingModel: false).nodes.map(\.nodeId).sorted()
        XCTAssertEqual(first, second)
        XCTAssertEqual(Set(second).count, second.count)
    }

    func test_embeddedModel_ofAFileChangedElsewhere_isIgnored() async throws {
        let (vm, _) = makeViewModel()
        vm.createStateMachine()
        let xml = try XCTUnwrap(vm.currentProject).toEditableNodeSet().exportToXML()
        // Another tool renamed a lowered node but kept the Extensions.
        let edited = xml.replacingOccurrences(of: "BrowseName=\"1:Idle\"", with: "BrowseName=\"1:Waiting\"")
        let url = try write(edited, name: "Edited.xml")

        let reopened = ProfessionalNodeSetEditorViewModel()
        let opened = await reopened.openNodeSet(from: url)
        XCTAssertTrue(opened)
        XCTAssertEqual(reopened.currentProject?.stateMachines.count, 0)
        XCTAssertFalse(reopened.importWarnings.isEmpty, "The fallback is reported")
        XCTAssertTrue(reopened.currentProject?.objects.contains { $0.browseName == "1:Waiting" } == true)
    }

    func test_markSaved_ignoresAProjectReplacedDuringTheSave() throws {
        let (vm, _) = makeViewModel(decision: .discard)
        vm.createObjectType()
        let old = try XCTUnwrap(vm.currentProject)
        let oldState = old.snapshot()

        // ⌘N while the old project was being exported in the background.
        XCTAssertTrue(vm.createProject(name: "New", namespaceUri: "urn:new", version: "1"))
        vm.createStructure()
        vm.markSaved(oldState, of: old, url: try temporaryURL())

        XCTAssertNil(vm.documentURL, "The new project is not bound to the old file")
        XCTAssertTrue(vm.isDirty, "The new project's changes are still unsaved")
        XCTAssertTrue(vm.hasUnsavedChanges)
    }

    func test_embeddedModel_decompression_isBounded() throws {
        let json = Data(repeating: UInt8(ascii: " "), count: 1_000_000)
        let compressed = try (json as NSData).compressed(using: .zlib) as Data
        XCTAssertLessThan(compressed.count, 10_000)
        XCTAssertNil(NodeSetProjectArchive.inflate(compressed, limit: 100_000), "Beyond the limit: no model")
        XCTAssertEqual(NodeSetProjectArchive.inflate(compressed, limit: 2_000_000), json)
        XCTAssertNil(NodeSetProjectArchive.inflate(Data("not zlib".utf8), limit: 1_000))

        let oversized = String(repeating: "A", count: NodeSetProjectArchive.maxPayloadLength + 4)
        XCTAssertNil(NodeSetProjectArchive.decode(oversized))
    }

    // Export of the modeled elements

    func test_renamedElements_areExportedUnderTheirNames_andFoundBySearch() async throws {
        let (vm, _) = makeViewModel()
        let project = try XCTUnwrap(vm.currentProject)
        vm.createEventType(); project.eventTypes[0].name = "MotorOverheatEventType"
        vm.createAlarmType(); project.alarmTypes[0].name = "MotorAlarm"
        vm.createStateMachine(); project.stateMachines[0].name = "MotorStates"
        vm.createProgram(); project.programs[0].name = "MotorProgram"
        vm.createInterface(); project.interfaces[0].name = "IMotor"

        let nodes = try await exportedNodes(vm)
        for name in ["MotorOverheatEventType", "MotorAlarm", "MotorStates", "MotorProgram", "IMotor"] {
            let node = nodes.first { $0.browseName == "1:\(name)" }
            XCTAssertNotNil(node, "\(name) is exported under its name")
            XCTAssertEqual(node?.displayName, name)
        }

        vm.searchText = "Motor"
        XCTAssertTrue(vm.matchesSearch(displayName: project.eventTypes[0].name, browseName: project.eventTypes[0].name,
                                       nodeId: project.eventTypes[0].nodeId))
    }

    func test_eventTypes_useTheStandardSupertype_andExportTheirProperties() async throws {
        let (vm, _) = makeViewModel()
        vm.createEventType()
        let event = try XCTUnwrap(vm.currentProject?.eventTypes.first)
        event.baseEventType = "ProgressEventType"
        vm.addProperty(event: event)
        event.properties[0].name = "Temperature"
        event.properties[0].dataType = "Double"

        let nodes = try await exportedNodes(vm)
        let eventNode = nodes.first { $0.nodeId == event.nodeId }
        XCTAssertEqual(reference(eventNode, "HasSubtype", forward: false), "i=11436")
        let property = try XCTUnwrap(nodes.first { $0.browseName == "1:Temperature" })
        XCTAssertEqual(reference(property, "HasProperty", forward: false), event.nodeId)
        XCTAssertEqual(reference(property, "HasModellingRule", forward: true), "i=78")
        XCTAssertEqual(property.nodeId, event.properties[0].nodeId, "Own NodeId, stable across renames")

        for entry in StandardEventTypes.all where entry.name != "BaseEventType" {
            XCTAssertNotEqual(entry.nodeId, "i=2041", "\(entry.name) has its own NodeId")
        }
    }

    func test_alarm_limits_confirmation_andSeverity_areExported() async throws {
        let (vm, _) = makeViewModel()
        vm.createAlarmType()
        let alarm = try XCTUnwrap(vm.currentProject?.alarmTypes.first)
        alarm.baseAlarmType = .exclusiveLimitAlarmType
        alarm.highHighLimit = 95
        alarm.confirmRequired = true
        alarm.severity = 700

        let nodes = try await exportedNodes(vm)
        let alarmNode = nodes.first { $0.nodeId == alarm.nodeId }
        XCTAssertEqual(reference(alarmNode, "HasSubtype", forward: false), "i=9341")
        let limit = try XCTUnwrap(nodes.first { $0.browseName == "HighHighLimit" })
        XCTAssertEqual(limit.value.flatMap(Double.init), 95)
        XCTAssertNil(nodes.first { $0.browseName == "LowLimit" }, "Unset limits are not exported")
        XCTAssertEqual(nodes.first { $0.browseName == "Severity" }?.value, "700")
        XCTAssertNotNil(nodes.first { $0.browseName == "ConfirmedState" })
        let confirm = try XCTUnwrap(nodes.first { $0.browseName == "Confirm" })
        XCTAssertEqual(confirm.methodDeclarationId, "i=9113")
        XCTAssertEqual(confirm.inputArguments.map(\.name), ["EventId", "Comment"])
    }

    func test_program_and_interface_members_areExported() async throws {
        let (vm, _) = makeViewModel()
        vm.createProgram()
        let program = try XCTUnwrap(vm.currentProject?.programs.first)
        vm.addVariable(to: program, input: true)
        program.hasSuspendMethod = true
        vm.createInterface()
        let interface = try XCTUnwrap(vm.currentProject?.interfaces.first)
        vm.addInterfaceProperty(to: interface)
        vm.addInterfaceMethod(to: interface)

        let nodes = try await exportedNodes(vm)
        let programNode = nodes.first { $0.nodeId == program.nodeId }
        XCTAssertEqual(reference(programNode, "HasSubtype", forward: false), "i=2391")
        let input = try XCTUnwrap(nodes.first { $0.nodeId == program.inputVariables[0].nodeId })
        XCTAssertEqual(reference(input, "HasComponent", forward: false), program.nodeId)
        XCTAssertEqual(nodes.first { $0.browseName == "Halt" }?.methodDeclarationId, "i=2429",
                       "The Stop toggle is the spec's Halt method")
        XCTAssertNotNil(nodes.first { $0.browseName == "Suspend" })

        let interfaceNode = nodes.first { $0.nodeId == interface.nodeId }
        XCTAssertEqual(reference(interfaceNode, "HasSubtype", forward: false), "i=17602")
        XCTAssertNotNil(nodes.first { $0.nodeId == interface.properties[0].nodeId })
        let method = try XCTUnwrap(nodes.first { $0.nodeId == interface.methods[0].nodeId })
        XCTAssertEqual(method.nodeClass, "Method")

        vm.createFunctionBlock()
        let block = try XCTUnwrap(vm.currentProject?.programs.last)
        let blockNode = try await exportedNodes(vm).first { $0.nodeId == block.nodeId }
        XCTAssertEqual(reference(blockNode, "HasSubtype", forward: false), "i=58", "No invented supertype")
    }

    func test_stateMachine_states_andTransitions() async throws {
        let (vm, _) = makeViewModel()
        vm.createStateMachine()
        let sm = try XCTUnwrap(vm.currentProject?.stateMachines.first)
        vm.addState(to: sm)
        vm.addTransition(to: sm)
        XCTAssertTrue(sm.states.allSatisfy { !$0.nodeId.isEmpty }, "Added states get a NodeId")
        XCTAssertTrue(sm.transitions.allSatisfy { !$0.nodeId.isEmpty })
        XCTAssertEqual(Set(sm.states.map(\.nodeId)).count, 3)
        XCTAssertTrue(vm.validate(), "\(vm.validationErrors.map(\.message))")

        let nodes = try await exportedNodes(vm)
        let idle = try XCTUnwrap(nodes.first { $0.nodeId == sm.states[0].nodeId })
        XCTAssertEqual(reference(idle, "HasTypeDefinition", forward: true), "i=2309", "Initial state")
        let running = try XCTUnwrap(nodes.first { $0.nodeId == sm.states[1].nodeId })
        XCTAssertEqual(reference(running, "HasTypeDefinition", forward: true), "i=2307")
        let transition = try XCTUnwrap(nodes.first { $0.nodeId == sm.transitions[0].nodeId })
        XCTAssertEqual(reference(transition, "HasComponent", forward: false), sm.nodeId)
        XCTAssertNotNil(nodes.first { $0.browseName == "StateNumber" && $0.parentNodeId == running.nodeId })
        XCTAssertNotNil(nodes.first { $0.browseName == "TransitionNumber" })

        // Removing a state removes its transitions.
        vm.removeState(sm.states[0], from: sm)
        XCTAssertTrue(sm.transitions.allSatisfy { $0.fromState != idle.nodeId && $0.toState != idle.nodeId })

        let empty = EditableTransition(name: "Broken")
        empty.nodeId = "ns=1;i=9999"
        sm.addTransition(empty)
        XCTAssertFalse(vm.validate())
        XCTAssertTrue(vm.validationErrors.contains { $0.message.contains("Broken") })
    }

    func test_union_andOptionSetToggle() async throws {
        let (vm, _) = makeViewModel()
        vm.createStructure()
        let union = try XCTUnwrap(vm.currentProject?.structures.first)
        union.isUnion = true
        union.addField(EditableStructureField(name: "A", dataType: "Int32", isOptional: true))

        let xml = try XCTUnwrap(vm.currentProject).toEditableNodeSet().exportToXML()
        XCTAssertTrue(xml.contains("IsUnion=\"true\""))
        XCTAssertFalse(xml.contains("IsOptional"), "IsOptional has no meaning in a union")
        XCTAssertTrue(xml.contains("<Reference ReferenceType=\"HasSubtype\" IsForward=\"false\">i=12756</Reference>"))

        vm.createEnumeration()
        let enumeration = try XCTUnwrap(vm.currentProject?.enumerations.first)
        vm.setOptionSet(enumeration, true)
        XCTAssertTrue(vm.currentProject?.optionSets.contains { $0 === enumeration } == true)
        XCTAssertFalse(vm.currentProject?.enumerations.contains { $0 === enumeration } == true)
    }

    // Types and pickers

    func test_supertypePicker_writesHasSubtype_andTypesHaveNoParentNodeId() async throws {
        let (vm, _) = makeViewModel()
        vm.createObjectType()
        vm.createObjectType()
        let project = try XCTUnwrap(vm.currentProject)
        let device = project.objectTypes[0], pump = project.objectTypes[1]
        XCTAssertNotEqual(device.browseName, pump.browseName, "Unique default names")
        vm.setSupertype(of: pump, to: device.nodeId)
        vm.createObject()
        let object = try XCTUnwrap(project.objects.first)
        vm.setTypeDefinition(of: object, to: pump.nodeId)

        let xml = project.toEditableNodeSet().exportToXML()
        let nodes = try await NodeSetParser().parse(xmlString: xml).nodes
        XCTAssertEqual(reference(nodes.first { $0.nodeId == pump.nodeId }, "HasSubtype", forward: false), device.nodeId)
        XCTAssertEqual(reference(nodes.first { $0.nodeId == object.nodeId }, "HasTypeDefinition", forward: true), pump.nodeId)
        XCTAssertEqual(project.objectTypes.filter { !$0.parentNodeId.isEmpty }.count, 0)
        XCTAssertFalse(xml.contains("<UAObjectType NodeId=\"\(pump.nodeId)\" BrowseName=\"\(pump.browseName)\" ParentNodeId"))
    }

    func test_legacyParentNodeIds_areMigrated() async throws {
        let xml = """
        <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd">
          <NamespaceUris><Uri>urn:legacy</Uri></NamespaceUris>
          <Models><Model ModelUri="urn:legacy" /></Models>
          <UAObjectType NodeId="ns=1;i=1" BrowseName="1:Device" ParentNodeId="i=58"><DisplayName>Device</DisplayName>
            <References><Reference ReferenceType="HasSubtype" IsForward="false">i=58</Reference></References></UAObjectType>
          <UAObjectType NodeId="ns=1;i=2" BrowseName="1:Pump" ParentNodeId="ns=1;i=1"><DisplayName>Pump</DisplayName>
            <References><Reference ReferenceType="HasSubtype" IsForward="false">i=58</Reference></References></UAObjectType>
          <UAObject NodeId="ns=1;i=3" BrowseName="1:P1" ParentNodeId="ns=1;i=2"><DisplayName>P1</DisplayName>
            <References><Reference ReferenceType="HasTypeDefinition">i=58</Reference></References></UAObject>
        </UANodeSet>
        """
        let project = NodeSetProject(from: try await NodeSetParser().parse(xmlString: xml))
        let pump = try XCTUnwrap(project.objectTypes.first { $0.nodeId == "ns=1;i=2" })
        XCTAssertEqual(pump.supertypeId(), "ns=1;i=1")
        XCTAssertEqual(pump.parentNodeId, "")
        let object = try XCTUnwrap(project.objects.first)
        XCTAssertEqual(object.typeDefinitionId(), "ns=1;i=2")
        XCTAssertEqual(object.parentNodeId, "")
    }

    func test_addChild_andInstantiate() async throws {
        let (vm, _) = makeViewModel()
        vm.createObjectType()
        let type = try XCTUnwrap(vm.currentProject?.objectTypes.first)
        let speed = try XCTUnwrap(vm.addChild(to: type, kind: .variable))
        speed.rename(displayName: "Speed")
        XCTAssertEqual(speed.modellingRule, .mandatory)
        XCTAssertEqual(vm.children(of: type).map(\.nodeId), [speed.nodeId])

        let instance = try XCTUnwrap(vm.instantiate(type))
        XCTAssertEqual(instance.typeDefinitionId(), type.nodeId)
        let copies = vm.children(of: instance)
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(copies.first?.displayName, "Speed")
        XCTAssertNil(copies.first?.modellingRule, "Instances carry no modelling rule")
        XCTAssertNotEqual(copies.first?.nodeId, speed.nodeId)

        let nodes = try await exportedNodes(vm)
        XCTAssertEqual(reference(nodes.first { $0.nodeId == speed.nodeId }, "HasModellingRule", forward: true), "i=78")
    }

    // Delete / duplicate / rename

    func test_deleteAndDuplicate_allElementKinds() throws {
        let (vm, _) = makeViewModel()
        let project = try buildRichProject(vm)
        let kinds: [ProfessionalNodeSetEditorViewModel.SelectedItem] = [
            .objectType(project.objectTypes[0]), .structure(project.structures[0]),
            .enumeration(project.enumerations[0]), .enumeration(project.optionSets[0]),
            .eventType(project.eventTypes[0]), .alarmType(project.alarmTypes[0]),
            .stateMachine(project.stateMachines[0]), .program(project.programs[0]),
            .interface(project.interfaces[0]), .object(project.objects[0])
        ]
        let countBefore = project.totalNodeCount
        for item in kinds { vm.duplicate(item) }
        XCTAssertEqual(project.totalNodeCount, countBefore + kinds.count)
        let ids = project.allNodeIdsIncludingNested
        XCTAssertEqual(ids.count, Set(ids).count, "Copies (with states and members) get fresh NodeIds")
        let copy = try XCTUnwrap(project.stateMachines.last)
        let copiedStates = Set(copy.states.map(\.nodeId))
        XCTAssertTrue(copy.transitions.allSatisfy { copiedStates.contains($0.fromState) && copiedStates.contains($0.toState) },
                      "Copied transitions point at the copied states")

        for item in kinds { vm.delete(item) }
        XCTAssertEqual(project.totalNodeCount, countBefore)
    }

    func test_delete_removesReferencesToTheNode() throws {
        let (vm, _) = makeViewModel()
        vm.createObjectType()
        let type = try XCTUnwrap(vm.currentProject?.objectTypes.first)
        vm.createObject()
        let object = try XCTUnwrap(vm.currentProject?.objects.first)
        vm.setTypeDefinition(of: object, to: type.nodeId)
        vm.delete(.objectType(type))
        XCTAssertFalse(object.references.contains { $0.targetNodeId == type.nodeId })
    }

    func test_renameNodeId_updatesAllUses() throws {
        let (vm, _) = makeViewModel()
        vm.createObjectType()
        let type = try XCTUnwrap(vm.currentProject?.objectTypes.first)
        vm.createObject()
        let object = try XCTUnwrap(vm.currentProject?.objects.first)
        vm.setTypeDefinition(of: object, to: type.nodeId)
        vm.createStructure()
        let structure = try XCTUnwrap(vm.currentProject?.structures.first)
        vm.createEventType()
        let event = try XCTUnwrap(vm.currentProject?.eventTypes.first)
        vm.addProperty(event: event)
        event.properties[0].dataType = structure.nodeId

        XCTAssertTrue(vm.renameNodeId(from: type.nodeId, to: "ns=1;s=MotorType"))
        XCTAssertEqual(type.nodeId, "ns=1;s=MotorType")
        XCTAssertEqual(object.typeDefinitionId(), "ns=1;s=MotorType")
        XCTAssertTrue(vm.renameNodeId(from: structure.nodeId, to: "ns=1;s=Measurement"))
        XCTAssertEqual(event.properties[0].dataType, "ns=1;s=Measurement")

        XCTAssertFalse(vm.renameNodeId(from: object.nodeId, to: "ns=1;s=MotorType"), "Used NodeIds are refused")
        XCTAssertFalse(vm.renameNodeId(from: object.nodeId, to: "not a node id"))
    }

    // Companion specifications

    func test_dependency_addsRequiredModel_andNamespace_butNoNodes() async throws {
        let (vm, _) = makeViewModel()
        let url = try write(Self.otherXML, name: "Opc.Ua.Other.NodeSet2.xml")
        let dependency = await vm.addDependency(from: url)
        XCTAssertEqual(dependency?.catalog.count, 2)
        let project = try XCTUnwrap(vm.currentProject)
        XCTAssertTrue(project.requiredModels.contains { $0.modelUri == "urn:other" && $0.version == "2.0" })
        XCTAssertEqual(project.namespaceUris, [NodeSetStandardIds.opcUaNamespaceUri, "urn:plant", "urn:other"])
        XCTAssertTrue(project.objects.isEmpty, "Specification nodes are not copied")
        XCTAssertEqual(vm.resolvedLabel(forNodeId: "ns=2;i=5000"), "Other  (ns=2;i=5000)")

        let second = await vm.addDependency(from: url)
        XCTAssertNil(second, "Adding the same specification twice is refused")
        XCTAssertEqual(project.dependencies.count, 1)
        XCTAssertEqual(project.requiredModels.filter { $0.modelUri == "urn:other" }.count, 1)

        let xml = project.toEditableNodeSet().exportToXML()
        let parsed = try await NodeSetParser().parse(xmlString: xml)
        XCTAssertFalse(parsed.nodes.contains { $0.nodeId.hasPrefix("ns=2;") })
        XCTAssertTrue(parsed.models.first?.requiredModels.contains { $0.modelUri == "urn:other" } == true)

        let wrong = await vm.addDependency(from: url, expectedModelUri: "http://opcfoundation.org/UA/DI/")
        XCTAssertNil(wrong, "A file of another model is refused for a listed specification")
    }

    // Undo

    func test_undoRedo_ofStructuralAndFieldEdits() throws {
        let (vm, _) = makeViewModel()
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        vm.undoManager = undoManager

        undoManager.beginUndoGrouping()
        vm.createObjectType()
        undoManager.endUndoGrouping()
        let project = try XCTUnwrap(vm.currentProject)
        let type = try XCTUnwrap(project.objectTypes.first)

        // A field edit becomes its own step once the edits settle.
        undoManager.beginUndoGrouping()
        type.nodeDescription = "Pump"
        vm.noteSettled()
        undoManager.endUndoGrouping()

        undoManager.beginUndoGrouping()
        vm.delete(.objectType(type))
        undoManager.endUndoGrouping()
        XCTAssertTrue(project.objectTypes.isEmpty)

        undoManager.undo()
        XCTAssertEqual(project.objectTypes.map(\.id), [type.id], "Undo brings the same type back")
        XCTAssertEqual(project.objectTypes.first?.nodeDescription, "Pump")
        undoManager.undo()
        XCTAssertEqual(project.objectTypes.first?.nodeDescription, "")
        undoManager.undo()
        XCTAssertTrue(project.objectTypes.isEmpty)
        undoManager.redo()
        XCTAssertEqual(project.objectTypes.count, 1)
        XCTAssertTrue(vm.isDirty)
    }

    func test_undo_ofADeletion_restoresThePosition_andStepsHoldOnlyTheDifference() throws {
        let (vm, _) = makeViewModel()
        for _ in 0..<5 { vm.createObjectType() }
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        vm.undoManager = undoManager
        XCTAssertEqual(undoManager.levelsOfUndo, UndoManager.nodeSetUndoLevels, "The history is capped")

        let project = try XCTUnwrap(vm.currentProject)
        let order = project.objectTypes.map(\.id)

        undoManager.beginUndoGrouping()
        vm.delete(.objectType(project.objectTypes[2]))
        undoManager.endUndoGrouping()
        XCTAssertEqual(project.objectTypes.count, 4)
        undoManager.undo()
        XCTAssertEqual(project.objectTypes.map(\.id), order, "Undo puts the type back at its place")

        // The stored pair of a deletion: the removed type and its predecessor.
        let before = project.snapshot()
        project.objectTypes.remove(at: 2)
        let (from, to) = NodeSetProject.compactedDelta(from: before, to: project.snapshot())
        XCTAssertEqual(from.objectTypes.map(\.id), [order[1], order[2]])
        XCTAssertEqual(to.objectTypes.map(\.id), [order[1]])
        XCTAssertTrue(from.model.structures.isEmpty && from.namespaceUris.isEmpty)
    }

    func test_switchingTheUndoManager_recordsPendingFieldEditsOnTheOldOne() throws {
        let (vm, _) = makeViewModel()
        vm.createObjectType()
        let type = try XCTUnwrap(vm.currentProject?.objectTypes.first)
        let first = UndoManager()
        first.groupsByEvent = false
        vm.adoptUndoManager(first, owner: UUID())

        // Edited, but not settled yet when the other window becomes key.
        first.beginUndoGrouping()
        type.nodeDescription = "Pump"
        let second = UndoManager()
        second.groupsByEvent = false
        vm.adoptUndoManager(second, owner: UUID())
        first.endUndoGrouping()

        XCTAssertTrue(first.canUndo, "The pending edit is a step of the window it was made in")
        XCTAssertFalse(second.canUndo, "The new window starts after it")
        first.undo()
        XCTAssertEqual(type.nodeDescription, "")
    }

    func test_releaseUndoManager_onlyByTheCurrentOwner() {
        let (vm, _) = makeViewModel()
        let manager = UndoManager()
        let replaced = UUID()
        let successor = UUID()
        vm.adoptUndoManager(manager, owner: replaced)
        // The successor appears before the replaced editor disappears.
        vm.adoptUndoManager(manager, owner: successor)
        vm.releaseUndoManager(owner: replaced)
        XCTAssertTrue(vm.undoManager === manager, "The successor keeps the manager")
        vm.releaseUndoManager(owner: successor)
        XCTAssertNil(vm.undoManager)
    }

    func test_professionalEditor_foldsTheProjectSidebar_inTheMainWindowTab() {
        // 980 pt window minus the 250 pt app sidebar and its divider.
        XCTAssertTrue(ProfessionalEditorColumnsMetrics.foldsSidebar(forWidth: 729))
        // Own window or hidden app sidebar at 980 pt: all three columns.
        XCTAssertFalse(ProfessionalEditorColumnsMetrics.foldsSidebar(forWidth: 980))
        XCTAssertFalse(ProfessionalEditorColumnsMetrics.foldsSidebar(
            forWidth: ProfessionalEditorColumnsMetrics.threeColumnWidth))
    }

    // Validation navigation

    func test_select_findsTheOwnerOfNestedNodes() throws {
        let (vm, _) = makeViewModel()
        vm.createStateMachine()
        let sm = try XCTUnwrap(vm.currentProject?.stateMachines.first)
        vm.createObject()
        XCTAssertTrue(vm.select(nodeId: sm.states[1].nodeId))
        XCTAssertEqual(vm.selectedItem?.id, sm.id)
        XCTAssertTrue(vm.select(nodeId: NodeSetExporter.derivedNodeId(for: sm.states[1].nodeId, suffix: "StateNumber")))
        XCTAssertEqual(vm.selectedItem?.id, sm.id)
        XCTAssertFalse(vm.select(nodeId: "ns=7;i=1"))
    }

    // Saving with validation errors

    func test_save_withErrors_asksFirst_andReportsTheCount() async throws {
        let (vm, prompts) = makeViewModel()
        // Two types with one NodeId: a validation error the export keeps.
        vm.createObjectType()
        vm.createObjectType()
        let project = try XCTUnwrap(vm.currentProject)
        XCTAssertEqual(project.objectTypes.count, 2)
        project.objectTypes[1].nodeId = project.objectTypes[0].nodeId
        let url = try temporaryURL()
        prompts.saveURL = url
        let answer = TestRef(false)
        var asked = 0
        vm.confirmSaveWithErrors = { name, problems in
            asked += 1
            XCTAssertEqual(name, vm.documentName)
            XCTAssertFalse(problems.isEmpty)
            return answer.value
        }

        let declined = await vm.save()
        XCTAssertFalse(declined, "Cancel in the question stops the save")
        XCTAssertEqual(asked, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(vm.isDirty)

        answer.value = true
        let saved = await vm.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(asked, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertGreaterThan(vm.lastSaveErrorCount, 0)

        // Export / Save As through the menu (save(to:)) reports, never asks.
        let exported = await vm.save(to: try temporaryURL("Other.NodeSet2.xml"))
        XCTAssertTrue(exported)
        XCTAssertEqual(asked, 2)
    }
}

@MainActor
final class NodeSetAutosaveTests: XCTestCase {

    func test_autosave_writesARecoveryCopy_andSavingRemovesIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("autosave-\(UUID().uuidString)")
        let previous = NodeSetAutosave.directory
        NodeSetAutosave.directory = folder
        addTeardownBlock {
            NodeSetAutosave.directory = previous
            try? FileManager.default.removeItem(at: folder)
        }

        let vm = ProfessionalNodeSetEditorViewModel()
        vm.isAutosaveEnabled = true
        vm.createProject(name: "Recover", namespaceUri: "urn:recover", version: "1")
        vm.createStateMachine()
        vm.noteSettled()
        for _ in 0..<100 where !ProfessionalNodeSetEditorViewModel.hasRecoverableAutosave {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(ProfessionalNodeSetEditorViewModel.hasRecoverableAutosave)

        let restored = ProfessionalNodeSetEditorViewModel()
        let recovered = await restored.recoverAutosave()
        XCTAssertTrue(recovered)
        XCTAssertEqual(restored.currentProject?.stateMachines.count, 1, "The copy keeps the modeled elements")
        XCTAssertTrue(restored.isDirty, "A recovered project is unsaved")
        XCTAssertNil(restored.documentURL)

        let url = folder.appendingPathComponent("Saved.NodeSet2.xml")
        let saved = await vm.save(to: url)
        XCTAssertTrue(saved)
        XCTAssertFalse(ProfessionalNodeSetEditorViewModel.hasRecoverableAutosave, "Saving removes the copy")
    }

    func test_leftoverCopy_isOfferedFirst_andNotRemovedByNewOrOpen() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("autosave-\(UUID().uuidString)")
        let previous = NodeSetAutosave.directory
        NodeSetAutosave.directory = folder
        addTeardownBlock {
            NodeSetAutosave.directory = previous
            try? FileManager.default.removeItem(at: folder)
        }
        let earlier = ProfessionalNodeSetEditorViewModel()
        earlier.createProject(name: "Crashed", namespaceUri: "urn:crashed", version: "1")
        earlier.createStructure()
        let xml = try XCTUnwrap(earlier.currentProject).toEditableNodeSet().exportToXML()
        try NodeSetAutosave.write(xml, to: NodeSetAutosave.fileURL)

        // Next launch: the editor appears, the copy must be offered first.
        let vm = ProfessionalNodeSetEditorViewModel()
        XCTAssertTrue(vm.enableAutosave())
        XCTAssertFalse(vm.isAutosaveEnabled)
        vm.createProject(name: "Other", namespaceUri: "urn:other", version: "1")
        vm.createObjectType()
        vm.createProject(name: "Third", namespaceUri: "urn:third", version: "1", discardingChanges: true)
        XCTAssertTrue(ProfessionalNodeSetEditorViewModel.hasRecoverableAutosave, "New does not remove the unseen copy")
        XCTAssertTrue(vm.enableAutosave(), "Still offered until answered")

        await vm.resolveRecovery(restore: true)
        XCTAssertEqual(vm.currentProject?.structures.count, 1)
        XCTAssertTrue(vm.isDirty)
        XCTAssertTrue(vm.isAutosaveEnabled)
        XCTAssertFalse(vm.enableAutosave(), "Asked once per launch")

        // Declining removes the copy.
        let declining = ProfessionalNodeSetEditorViewModel()
        XCTAssertTrue(declining.enableAutosave())
        await declining.resolveRecovery(restore: false)
        XCTAssertFalse(ProfessionalNodeSetEditorViewModel.hasRecoverableAutosave)
        XCTAssertTrue(declining.isAutosaveEnabled)
        XCTAssertFalse(ProfessionalNodeSetEditorViewModel().enableAutosave(), "Nothing to offer without a copy")
    }


    func test_autosave_writesTheLastEditOfABurst_afterTheInterval() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("autosave-\(UUID().uuidString)")
        let previous = NodeSetAutosave.directory
        let previousInterval = NodeSetAutosave.interval
        NodeSetAutosave.directory = folder
        NodeSetAutosave.interval = .seconds(1)
        addTeardownBlock {
            NodeSetAutosave.directory = previous
            NodeSetAutosave.interval = previousInterval
            try? FileManager.default.removeItem(at: folder)
        }

        let vm = ProfessionalNodeSetEditorViewModel()
        vm.isAutosaveEnabled = true
        vm.createProject(name: "Burst", namespaceUri: "urn:burst", version: "1")
        vm.createStateMachine()
        vm.noteSettled()
        for _ in 0..<100 where !ProfessionalNodeSetEditorViewModel.hasRecoverableAutosave {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(ProfessionalNodeSetEditorViewModel.hasRecoverableAutosave)

        // Inside the interval: not written now, but once the interval has passed.
        vm.createStructure()
        vm.noteSettled()
        var structures = 0
        for _ in 0..<150 where structures == 0 {
            try await Task.sleep(for: .milliseconds(20))
            let copy = ProfessionalNodeSetEditorViewModel()
            if await copy.recoverAutosave() { structures = copy.currentProject?.structures.count ?? 0 }
        }
        XCTAssertEqual(structures, 1, "The recovery copy contains the last edit")

        // Saving removes the copy.
        let saved = await vm.save(to: folder.appendingPathComponent("Saved.NodeSet2.xml"))
        XCTAssertTrue(saved)
        XCTAssertFalse(ProfessionalNodeSetEditorViewModel.hasRecoverableAutosave)
    }

    func test_autosave_editDuringTheExport_isWrittenAfterwards() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("autosave-\(UUID().uuidString)")
        let previous = NodeSetAutosave.directory
        let previousInterval = NodeSetAutosave.interval
        NodeSetAutosave.directory = folder
        NodeSetAutosave.interval = .milliseconds(500)
        addTeardownBlock {
            NodeSetAutosave.directory = previous
            NodeSetAutosave.interval = previousInterval
            try? FileManager.default.removeItem(at: folder)
        }

        let vm = ProfessionalNodeSetEditorViewModel()
        vm.isAutosaveEnabled = true
        vm.createProject(name: "During", namespaceUri: "urn:during", version: "1")
        vm.createStateMachine()
        vm.noteSettled()
        // The write starts first and waits for its export off the main actor;
        // this edit lands while that export runs.
        await Task.yield()
        vm.createStructure()
        vm.noteSettled()

        var structures = 0
        for _ in 0..<150 where structures == 0 {
            try await Task.sleep(for: .milliseconds(20))
            let copy = ProfessionalNodeSetEditorViewModel()
            if await copy.recoverAutosave() { structures = copy.currentProject?.structures.count ?? 0 }
        }
        XCTAssertEqual(structures, 1, "The edit made during the export reaches the recovery copy")

        let saved = await vm.save(to: folder.appendingPathComponent("Saved.NodeSet2.xml"))
        XCTAssertTrue(saved)
    }

    func test_quit_dontSaveHere_thenCancelInTheClassicEditor_keepsTheRecoveryCopy() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("autosave-\(UUID().uuidString)")
        let previous = NodeSetAutosave.directory
        NodeSetAutosave.directory = folder
        addTeardownBlock {
            NodeSetAutosave.directory = previous
            try? FileManager.default.removeItem(at: folder)
        }

        let professional = ProfessionalNodeSetEditorViewModel()
        professional.confirmDiscard = { _ in .discard }
        professional.isAutosaveEnabled = true
        professional.createProject(name: "Quit", namespaceUri: "urn:quit", version: "1")
        professional.createObjectType()
        professional.noteSettled()
        for _ in 0..<100 where !ProfessionalNodeSetEditorViewModel.hasRecoverableAutosave {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(ProfessionalNodeSetEditorViewModel.hasRecoverableAutosave)

        let classic = NodeSetEditorViewModel()
        let classicDecision = TestRef(NodeSetDiscardDecision.cancel)
        classic.confirmDiscard = { _ in classicDecision.value }
        classic.createNewNodeSet()
        classic.createNode(ofClass: .object)

        XCTAssertEqual(NodeSetDocumentGuard.terminationReply(professional: professional, classic: classic), .terminateCancel)
        XCTAssertTrue(ProfessionalNodeSetEditorViewModel.hasRecoverableAutosave,
                      "The quit was cancelled, the unsaved project keeps its recovery copy")

        classicDecision.value = .discard
        XCTAssertEqual(NodeSetDocumentGuard.terminationReply(professional: professional, classic: classic), .terminateNow)
        XCTAssertFalse(ProfessionalNodeSetEditorViewModel.hasRecoverableAutosave, "Quitting removes it")
    }
}
