//
//  NodeSetProjectSnapshot.swift
//  OPC_player
//
//  Value copies of a Professional-Editor project (NodeSetProject). They
//  serve three purposes: the unsaved-changes check (compare with the saved
//  state), undo / redo (restore a delta between two snapshots) and the
//  lossless project file (the modeled elements are embedded as JSON in the
//  saved NodeSet, see NodeSetProjectArchive).
//  Author: Lucas Abdulwahed
//

import Foundation

// Element snapshots (Codable: embedded in saved NodeSets)

nonisolated struct StructureFieldSnapshot: Codable, Sendable, Hashable, Identifiable {
    var id: UUID
    var name: String
    var dataType: String
    var valueRank: Int
    var arrayDimensions: String
    var description: String
    var isOptional: Bool
    var maxStringLength: UInt32
    var allowSubTypes: Bool
}

nonisolated struct StructureSnapshot: Codable, Sendable, Hashable, Identifiable {
    var id: UUID
    var name: String
    var nodeId: String
    var description: String
    var isAbstract: Bool
    var baseType: String
    var isUnion: Bool
    var fields: [StructureFieldSnapshot]
}

nonisolated struct EnumValueSnapshot: Codable, Sendable, Hashable, Identifiable {
    var id: UUID
    var name: String
    var value: Int64
    var description: String
}

nonisolated struct EnumerationSnapshot: Codable, Sendable, Hashable, Identifiable {
    var id: UUID
    var name: String
    var nodeId: String
    var description: String
    var isOptionSet: Bool
    var optionSetBaseType: OptionSetBaseType
    var values: [EnumValueSnapshot]
}

nonisolated struct EventPropertySnapshot: Codable, Sendable, Hashable, Identifiable {
    var id: UUID
    var nodeId: String
    var name: String
    var dataType: String
    var valueRank: Int
    var description: String
    var modellingRule: ModellingRule
}

nonisolated struct EventTypeSnapshot: Codable, Sendable, Hashable, Identifiable {
    var id: UUID
    var name: String
    var nodeId: String
    var description: String
    var isAbstract: Bool
    var baseEventType: String
    var properties: [EventPropertySnapshot]
    var severity: UInt16
}

nonisolated struct AlarmTypeSnapshot: Codable, Sendable, Hashable, Identifiable {
    var id: UUID
    var name: String
    var nodeId: String
    var description: String
    var baseAlarmType: EditableAlarmType.AlarmBaseType
    var isAbstract: Bool
    var enabledState: Bool
    var activeState: Bool
    var acknowledgeRequired: Bool
    var confirmRequired: Bool
    var severity: UInt16
    var suppressionEnabled: Bool
    var shelvingEnabled: Bool
    var highHighLimit: Double?
    var highLimit: Double?
    var lowLimit: Double?
    var lowLowLimit: Double?
    var properties: [EventPropertySnapshot]
}

nonisolated struct StateSnapshot: Codable, Sendable, Hashable, Identifiable {
    var id: UUID
    var name: String
    var nodeId: String
    var stateNumber: UInt32
    var description: String
    var isInitial: Bool
    var isFinal: Bool
    var hasSubStateMachine: Bool
    var subStateMachineNodeId: String
}

nonisolated struct TransitionSnapshot: Codable, Sendable, Hashable, Identifiable {
    var id: UUID
    var name: String
    var nodeId: String
    var transitionNumber: UInt32
    var fromState: String
    var toState: String
    var description: String
    var hasCause: String
    var hasEffect: String
}

nonisolated struct StateMachineSnapshot: Codable, Sendable, Hashable, Identifiable {
    var id: UUID
    var name: String
    var nodeId: String
    var description: String
    var states: [StateSnapshot]
    var transitions: [TransitionSnapshot]
    var initialState: String
    var isFinite: Bool
}

nonisolated struct ProgramVariableSnapshot: Codable, Sendable, Hashable, Identifiable {
    var id: UUID
    var nodeId: String
    var name: String
    var dataType: String
    var valueRank: Int
    var initialValue: String
    var description: String
    var retain: Bool
}

nonisolated struct ProgramSnapshot: Codable, Sendable, Hashable, Identifiable {
    var id: UUID
    var name: String
    var nodeId: String
    var description: String
    var programType: EditableProgram.ProgramType
    var inputVariables: [ProgramVariableSnapshot]
    var outputVariables: [ProgramVariableSnapshot]
    var inOutVariables: [ProgramVariableSnapshot]
    var localVariables: [ProgramVariableSnapshot]
    var hasStartMethod: Bool
    var hasStopMethod: Bool
    var hasSuspendMethod: Bool
    var hasResumeMethod: Bool
    var hasResetMethod: Bool
    var currentState: EditableProgram.ProgramState
}

nonisolated struct MethodArgumentSnapshot: Codable, Sendable, Hashable, Identifiable {
    var id: UUID
    var name: String
    var dataType: String
    var valueRank: Int
    var description: String
}

nonisolated struct InterfacePropertySnapshot: Codable, Sendable, Hashable, Identifiable {
    var id: UUID
    var nodeId: String
    var name: String
    var dataType: String
    var valueRank: Int
    var accessLevel: UInt8
    var modellingRule: ModellingRule
}

nonisolated struct InterfaceMethodSnapshot: Codable, Sendable, Hashable, Identifiable {
    var id: UUID
    var nodeId: String
    var name: String
    var description: String
    var inputArguments: [MethodArgumentSnapshot]
    var outputArguments: [MethodArgumentSnapshot]
    var modellingRule: ModellingRule
}

nonisolated struct InterfaceSnapshot: Codable, Sendable, Hashable, Identifiable {
    var id: UUID
    var name: String
    var nodeId: String
    var description: String
    var isAbstract: Bool
    var baseInterfaces: [String]
    var properties: [InterfacePropertySnapshot]
    var methods: [InterfaceMethodSnapshot]
}

// Dependencies (companion specifications)

/// A NodeSet the project builds on (DI, Machinery, …). Its nodes are a
/// read-only catalog for the pickers; they are never exported. The export
/// lists the model as RequiredModel and its URI in the namespace table.
nonisolated struct NodeSetProjectDependency: Codable, Sendable, Hashable, Identifiable {
    /// Node of the dependency, NodeId already in the project's namespace indices.
    struct CatalogEntry: Sendable, Hashable {
        var nodeId: String
        var browseName: String
        var displayName: String
        var nodeClass: EditableNodeClass
        /// Supertype (inverse HasSubtype) for type nodes, "" otherwise.
        var supertypeId: String
    }

    var name: String
    var modelUri: String
    var version: String?
    var publicationDate: String?
    var fileName: String
    /// Not stored in project files; reloaded from the specification file.
    var catalog: [CatalogEntry] = []

    var id: String { modelUri }
    var isLoaded: Bool { !catalog.isEmpty }

    private enum CodingKeys: String, CodingKey {
        case name, modelUri, version, publicationDate, fileName
    }
}

// Project model (the part a NodeSet cannot express)

/// The modeled elements of a project that the NodeSet only contains in
/// lowered form (structures, enumerations, events, alarms, state machines,
/// programs, interfaces) plus project metadata. Embedded in saved files.
nonisolated struct NodeSetProjectModel: Codable, Sendable, Equatable {
    static let currentFormatVersion = 1

    var formatVersion = NodeSetProjectModel.currentFormatVersion
    var name: String
    var structures: [StructureSnapshot] = []
    var enumerations: [EnumerationSnapshot] = []
    var optionSets: [EnumerationSnapshot] = []
    var eventTypes: [EventTypeSnapshot] = []
    var alarmTypes: [AlarmTypeSnapshot] = []
    var stateMachines: [StateMachineSnapshot] = []
    var programs: [ProgramSnapshot] = []
    var interfaces: [InterfaceSnapshot] = []
    var dependencies: [NodeSetProjectDependency] = []
    /// Nodes these elements were exported as: NodeId → BrowseName. Opening
    /// a file whose nodes no longer match (edited by another tool) ignores
    /// the embedded model.
    var exportedNodes: [String: String] = [:]
}

// Whole project

nonisolated struct NodeSetProjectSnapshot: Sendable, Equatable {
    var version: String
    var publicationDate: Date
    var createdAt: Date
    var namespaceUris: [String]
    var modelNamespaceIndex: Int
    var aliases: [AliasSnapshot]
    var requiredModels: [RequiredModelSnapshot]
    var additionalModels: [NodeSetModelInfo]
    var modelExtraAttributes: [NodeSetXMLAttribute]
    var extensionsXml: String?

    var objectTypes: [NodeSnapshot]
    var variableTypes: [NodeSnapshot]
    var referenceTypes: [NodeSnapshot]
    var dataTypes: [NodeSnapshot]
    var methods: [NodeSnapshot]
    var objects: [NodeSnapshot]
    var variables: [NodeSnapshot]

    /// Name, modeled elements and dependencies.
    var model: NodeSetProjectModel
}

// Snapshot / restore of the element classes

extension EditableStructuredDataType {
    var snapshot: StructureSnapshot {
        StructureSnapshot(id: id, name: name, nodeId: nodeId, description: description, isAbstract: isAbstract,
                          baseType: baseType, isUnion: isUnion, fields: fields.map(\.snapshot))
    }

    func apply(_ s: StructureSnapshot) {
        if name != s.name { name = s.name }
        if nodeId != s.nodeId { nodeId = s.nodeId }
        if description != s.description { description = s.description }
        if isAbstract != s.isAbstract { isAbstract = s.isAbstract }
        if baseType != s.baseType { baseType = s.baseType }
        if isUnion != s.isUnion { isUnion = s.isUnion }
        if fields.map(\.snapshot) != s.fields {
            fields = NodeSetProjectRestore.reuse(s.fields, from: fields, make: { EditableStructureField(id: $0.id) },
                                                 apply: { $0.apply($1) })
        }
    }
}

extension EditableStructureField {
    var snapshot: StructureFieldSnapshot {
        StructureFieldSnapshot(id: id, name: name, dataType: dataType, valueRank: valueRank,
                               arrayDimensions: arrayDimensions, description: description, isOptional: isOptional,
                               maxStringLength: maxStringLength, allowSubTypes: allowSubTypes)
    }

    func apply(_ s: StructureFieldSnapshot) {
        name = s.name; dataType = s.dataType; valueRank = s.valueRank; arrayDimensions = s.arrayDimensions
        description = s.description; isOptional = s.isOptional; maxStringLength = s.maxStringLength
        allowSubTypes = s.allowSubTypes
    }
}

extension EditableEnumeration {
    var snapshot: EnumerationSnapshot {
        EnumerationSnapshot(id: id, name: name, nodeId: nodeId, description: description, isOptionSet: isOptionSet,
                            optionSetBaseType: optionSetBaseType, values: values.map(\.snapshot))
    }

    func apply(_ s: EnumerationSnapshot) {
        if name != s.name { name = s.name }
        if nodeId != s.nodeId { nodeId = s.nodeId }
        if description != s.description { description = s.description }
        if optionSetBaseType != s.optionSetBaseType { optionSetBaseType = s.optionSetBaseType }
        // Before the values: switching the kind converts values, the
        // snapshot's values must win.
        if isOptionSet != s.isOptionSet { isOptionSet = s.isOptionSet }
        if values.map(\.snapshot) != s.values {
            values = NodeSetProjectRestore.reuse(s.values, from: values, make: { EditableEnumValue(id: $0.id) },
                                                 apply: { $0.apply($1) })
        }
    }
}

extension EditableEnumValue {
    var snapshot: EnumValueSnapshot {
        EnumValueSnapshot(id: id, name: name, value: value, description: description)
    }

    func apply(_ s: EnumValueSnapshot) {
        if name != s.name { name = s.name }
        if value != s.value { value = s.value }
        if description != s.description { description = s.description }
    }
}

extension EditableEventProperty {
    var snapshot: EventPropertySnapshot {
        EventPropertySnapshot(id: id, nodeId: nodeId, name: name, dataType: dataType, valueRank: valueRank,
                              description: description, modellingRule: modellingRule)
    }

    func apply(_ s: EventPropertySnapshot) {
        nodeId = s.nodeId; name = s.name; dataType = s.dataType; valueRank = s.valueRank
        description = s.description; modellingRule = s.modellingRule
    }
}

extension EditableEventType {
    var snapshot: EventTypeSnapshot {
        EventTypeSnapshot(id: id, name: name, nodeId: nodeId, description: description, isAbstract: isAbstract,
                          baseEventType: baseEventType, properties: properties.map(\.snapshot), severity: severity)
    }

    func apply(_ s: EventTypeSnapshot) {
        if name != s.name { name = s.name }
        if nodeId != s.nodeId { nodeId = s.nodeId }
        if description != s.description { description = s.description }
        if isAbstract != s.isAbstract { isAbstract = s.isAbstract }
        if baseEventType != s.baseEventType { baseEventType = s.baseEventType }
        if severity != s.severity { severity = s.severity }
        if properties.map(\.snapshot) != s.properties {
            properties = NodeSetProjectRestore.reuse(s.properties, from: properties,
                                                     make: { EditableEventProperty(id: $0.id) }, apply: { $0.apply($1) })
        }
    }
}

extension EditableAlarmType {
    var snapshot: AlarmTypeSnapshot {
        AlarmTypeSnapshot(id: id, name: name, nodeId: nodeId, description: description, baseAlarmType: baseAlarmType,
                          isAbstract: isAbstract, enabledState: enabledState, activeState: activeState,
                          acknowledgeRequired: acknowledgeRequired, confirmRequired: confirmRequired,
                          severity: severity, suppressionEnabled: suppressionEnabled, shelvingEnabled: shelvingEnabled,
                          highHighLimit: highHighLimit, highLimit: highLimit, lowLimit: lowLimit,
                          lowLowLimit: lowLowLimit, properties: properties.map(\.snapshot))
    }

    func apply(_ s: AlarmTypeSnapshot) {
        if snapshot == s { return }
        name = s.name; nodeId = s.nodeId; description = s.description; baseAlarmType = s.baseAlarmType
        isAbstract = s.isAbstract; enabledState = s.enabledState; activeState = s.activeState
        acknowledgeRequired = s.acknowledgeRequired; confirmRequired = s.confirmRequired; severity = s.severity
        suppressionEnabled = s.suppressionEnabled; shelvingEnabled = s.shelvingEnabled
        highHighLimit = s.highHighLimit; highLimit = s.highLimit; lowLimit = s.lowLimit; lowLowLimit = s.lowLowLimit
        if properties.map(\.snapshot) != s.properties {
            properties = NodeSetProjectRestore.reuse(s.properties, from: properties,
                                                     make: { EditableEventProperty(id: $0.id) }, apply: { $0.apply($1) })
        }
    }
}

extension EditableState {
    var snapshot: StateSnapshot {
        StateSnapshot(id: id, name: name, nodeId: nodeId, stateNumber: stateNumber, description: description,
                      isInitial: isInitial, isFinal: isFinal, hasSubStateMachine: hasSubStateMachine,
                      subStateMachineNodeId: subStateMachineNodeId)
    }

    func apply(_ s: StateSnapshot) {
        name = s.name; nodeId = s.nodeId; stateNumber = s.stateNumber; description = s.description
        isInitial = s.isInitial; isFinal = s.isFinal; hasSubStateMachine = s.hasSubStateMachine
        subStateMachineNodeId = s.subStateMachineNodeId
    }
}

extension EditableTransition {
    var snapshot: TransitionSnapshot {
        TransitionSnapshot(id: id, name: name, nodeId: nodeId, transitionNumber: transitionNumber,
                           fromState: fromState, toState: toState, description: description,
                           hasCause: hasCause, hasEffect: hasEffect)
    }

    func apply(_ s: TransitionSnapshot) {
        name = s.name; nodeId = s.nodeId; transitionNumber = s.transitionNumber; fromState = s.fromState
        toState = s.toState; description = s.description; hasCause = s.hasCause; hasEffect = s.hasEffect
    }
}

extension EditableStateMachine {
    var snapshot: StateMachineSnapshot {
        StateMachineSnapshot(id: id, name: name, nodeId: nodeId, description: description,
                             states: states.map(\.snapshot), transitions: transitions.map(\.snapshot),
                             initialState: initialState, isFinite: isFinite)
    }

    func apply(_ s: StateMachineSnapshot) {
        if name != s.name { name = s.name }
        if nodeId != s.nodeId { nodeId = s.nodeId }
        if description != s.description { description = s.description }
        if initialState != s.initialState { initialState = s.initialState }
        if isFinite != s.isFinite { isFinite = s.isFinite }
        if states.map(\.snapshot) != s.states {
            states = NodeSetProjectRestore.reuse(s.states, from: states, make: { EditableState(id: $0.id) },
                                                 apply: { $0.apply($1) })
        }
        if transitions.map(\.snapshot) != s.transitions {
            transitions = NodeSetProjectRestore.reuse(s.transitions, from: transitions,
                                                      make: { EditableTransition(id: $0.id) }, apply: { $0.apply($1) })
        }
    }
}

extension EditableProgramVariable {
    var snapshot: ProgramVariableSnapshot {
        ProgramVariableSnapshot(id: id, nodeId: nodeId, name: name, dataType: dataType, valueRank: valueRank,
                                initialValue: initialValue, description: description, retain: retain)
    }

    func apply(_ s: ProgramVariableSnapshot) {
        nodeId = s.nodeId; name = s.name; dataType = s.dataType; valueRank = s.valueRank
        initialValue = s.initialValue; description = s.description; retain = s.retain
    }
}

extension EditableProgram {
    var snapshot: ProgramSnapshot {
        ProgramSnapshot(id: id, name: name, nodeId: nodeId, description: description, programType: programType,
                        inputVariables: inputVariables.map(\.snapshot), outputVariables: outputVariables.map(\.snapshot),
                        inOutVariables: inOutVariables.map(\.snapshot), localVariables: localVariables.map(\.snapshot),
                        hasStartMethod: hasStartMethod, hasStopMethod: hasStopMethod,
                        hasSuspendMethod: hasSuspendMethod, hasResumeMethod: hasResumeMethod,
                        hasResetMethod: hasResetMethod, currentState: currentState)
    }

    func apply(_ s: ProgramSnapshot) {
        if snapshot == s { return }
        name = s.name; nodeId = s.nodeId; description = s.description; programType = s.programType
        hasStartMethod = s.hasStartMethod; hasStopMethod = s.hasStopMethod; hasSuspendMethod = s.hasSuspendMethod
        hasResumeMethod = s.hasResumeMethod; hasResetMethod = s.hasResetMethod; currentState = s.currentState
        func restore(_ list: [ProgramVariableSnapshot], _ current: [EditableProgramVariable]) -> [EditableProgramVariable] {
            NodeSetProjectRestore.reuse(list, from: current, make: { EditableProgramVariable(id: $0.id) },
                                        apply: { $0.apply($1) })
        }
        if inputVariables.map(\.snapshot) != s.inputVariables { inputVariables = restore(s.inputVariables, inputVariables) }
        if outputVariables.map(\.snapshot) != s.outputVariables { outputVariables = restore(s.outputVariables, outputVariables) }
        if inOutVariables.map(\.snapshot) != s.inOutVariables { inOutVariables = restore(s.inOutVariables, inOutVariables) }
        if localVariables.map(\.snapshot) != s.localVariables { localVariables = restore(s.localVariables, localVariables) }
    }
}

extension EditableMethodArgument {
    var snapshot: MethodArgumentSnapshot {
        MethodArgumentSnapshot(id: id, name: name, dataType: dataType, valueRank: valueRank, description: description)
    }

    func apply(_ s: MethodArgumentSnapshot) {
        name = s.name; dataType = s.dataType; valueRank = s.valueRank; description = s.description
    }
}

extension EditableInterfaceProperty {
    var snapshot: InterfacePropertySnapshot {
        InterfacePropertySnapshot(id: id, nodeId: nodeId, name: name, dataType: dataType, valueRank: valueRank,
                                  accessLevel: accessLevel, modellingRule: modellingRule)
    }

    func apply(_ s: InterfacePropertySnapshot) {
        nodeId = s.nodeId; name = s.name; dataType = s.dataType; valueRank = s.valueRank
        accessLevel = s.accessLevel; modellingRule = s.modellingRule
    }
}

extension EditableInterfaceMethod {
    var snapshot: InterfaceMethodSnapshot {
        InterfaceMethodSnapshot(id: id, nodeId: nodeId, name: name, description: description,
                                inputArguments: inputArguments.map(\.snapshot),
                                outputArguments: outputArguments.map(\.snapshot), modellingRule: modellingRule)
    }

    func apply(_ s: InterfaceMethodSnapshot) {
        nodeId = s.nodeId; name = s.name; description = s.description; modellingRule = s.modellingRule
        if inputArguments.map(\.snapshot) != s.inputArguments {
            inputArguments = NodeSetProjectRestore.reuse(s.inputArguments, from: inputArguments,
                                                         make: { EditableMethodArgument(id: $0.id) }, apply: { $0.apply($1) })
        }
        if outputArguments.map(\.snapshot) != s.outputArguments {
            outputArguments = NodeSetProjectRestore.reuse(s.outputArguments, from: outputArguments,
                                                          make: { EditableMethodArgument(id: $0.id) }, apply: { $0.apply($1) })
        }
    }
}

extension EditableInterface {
    var snapshot: InterfaceSnapshot {
        InterfaceSnapshot(id: id, name: name, nodeId: nodeId, description: description, isAbstract: isAbstract,
                          baseInterfaces: baseInterfaces, properties: properties.map(\.snapshot),
                          methods: methods.map(\.snapshot))
    }

    func apply(_ s: InterfaceSnapshot) {
        if name != s.name { name = s.name }
        if nodeId != s.nodeId { nodeId = s.nodeId }
        if description != s.description { description = s.description }
        if isAbstract != s.isAbstract { isAbstract = s.isAbstract }
        if baseInterfaces != s.baseInterfaces { baseInterfaces = s.baseInterfaces }
        if properties.map(\.snapshot) != s.properties {
            properties = NodeSetProjectRestore.reuse(s.properties, from: properties,
                                                     make: { EditableInterfaceProperty(id: $0.id) }, apply: { $0.apply($1) })
        }
        if methods.map(\.snapshot) != s.methods {
            methods = NodeSetProjectRestore.reuse(s.methods, from: methods,
                                                  make: { EditableInterfaceMethod(id: $0.id) }, apply: { $0.apply($1) })
        }
    }
}

// Helpers

@MainActor
enum NodeSetProjectRestore {
    /// Objects for `snapshots`: existing instances (same id) are reused and
    /// updated, so selections and open editors keep their objects.
    static func reuse<Object: AnyObject & Identifiable, State: Identifiable>(
        _ snapshots: [State], from current: [Object], make: (State) -> Object, apply: (Object, State) -> Void
    ) -> [Object] where Object.ID == UUID, State.ID == UUID {
        var instances: [UUID: Object] = [:]
        for object in current { instances[object.id] = object }
        return snapshots.map { state in
            let object = instances[state.id] ?? make(state)
            apply(object, state)
            return object
        }
    }
}
