//
//  AdvancedOPCModels.swift
//  OPC_player
//
//  Advanced OPC UA models for professional NodeSet creation
//  Supports: Structured Types, Enumerations, Option Sets, Events, Alarms,
//  State Machines, Programs, Interfaces, Access Control, Historical Data
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//
//  Every stored model property reports its edits to NodeSetChangeTracker
//  (unsaved-changes state and undo of field edits).
//

import Foundation
import SwiftUI

// Structured Data Type Definition

@MainActor
@Observable
final class EditableStructuredDataType: Identifiable {
    let id: UUID
    var name: String { didSet { noteNodeSetModelChange() } }
    var nodeId: String { didSet { noteNodeSetModelChange() } }
    var description: String { didSet { noteNodeSetModelChange() } }
    var isAbstract: Bool { didSet { noteNodeSetModelChange() } }
    /// Supertype: "Structure", "Union" or the NodeId of another structure.
    var baseType: String { didSet { noteNodeSetModelChange() } }
    var fields: [EditableStructureField] { didSet { noteNodeSetModelChange() } }
    var isUnion: Bool { didSet { noteNodeSetModelChange() } }

    init(
        id: UUID = UUID(),
        name: String = "NewStructure",
        nodeId: String = "",
        description: String = "",
        isAbstract: Bool = false,
        baseType: String = "Structure",
        isUnion: Bool = false
    ) {
        self.id = id
        self.name = name
        self.nodeId = nodeId
        self.description = description
        self.isAbstract = isAbstract
        self.baseType = baseType
        self.fields = []
        self.isUnion = isUnion
    }

    func addField(_ field: EditableStructureField) {
        fields.append(field)
    }

    func removeField(_ field: EditableStructureField) {
        fields.removeAll { $0.id == field.id }
    }

    /// Copy with a fresh NodeId in `namespaceIndex`; by default the
    /// namespace of this type's own NodeId (ns=1 when it has none).
    func duplicate(namespaceIndex: Int? = nil) -> EditableStructuredDataType {
        let copy = EditableStructuredDataType(
            name: "\(name)_Copy",
            nodeId: "",
            description: description,
            isAbstract: isAbstract,
            baseType: baseType,
            isUnion: isUnion
        )
        copy.fields = fields.map { $0.duplicate() }
        // Fresh unique NodeId instead of empty — no shared counter is reachable
        // here, so derive a collision-free string id from the copy's UUID.
        // A model type never lives in ns=0; fall back to the first model namespace.
        let own = OPCUANodeId.parse(nodeId).map { Int($0.namespaceIndex) }.flatMap { $0 > 0 ? $0 : nil }
        let ns = max(namespaceIndex ?? own ?? 1, 1)
        copy.nodeId = "ns=\(ns);s=\(copy.name)-\(copy.id.uuidString.prefix(8))"
        return copy
    }
}

@MainActor
@Observable
final class EditableStructureField: Identifiable {
    let id: UUID
    var name: String { didSet { noteNodeSetModelChange() } }
    var dataType: String { didSet { noteNodeSetModelChange() } }
    var valueRank: Int { didSet { noteNodeSetModelChange() } }  // -1 = scalar, 0+ = array dimension
    var arrayDimensions: String { didSet { noteNodeSetModelChange() } }
    var description: String { didSet { noteNodeSetModelChange() } }
    var isOptional: Bool { didSet { noteNodeSetModelChange() } }
    var maxStringLength: UInt32 { didSet { noteNodeSetModelChange() } }
    var allowSubTypes: Bool { didSet { noteNodeSetModelChange() } }

    init(
        id: UUID = UUID(),
        name: String = "Field1",
        dataType: String = "String",
        valueRank: Int = -1,
        isOptional: Bool = false
    ) {
        self.id = id
        self.name = name
        self.dataType = dataType
        self.valueRank = valueRank
        self.arrayDimensions = ""
        self.description = ""
        self.isOptional = isOptional
        self.maxStringLength = 0
        self.allowSubTypes = false
    }

    func duplicate() -> EditableStructureField {
        let copy = EditableStructureField(
            name: name,
            dataType: dataType,
            valueRank: valueRank,
            isOptional: isOptional
        )
        copy.arrayDimensions = arrayDimensions
        copy.description = description
        copy.maxStringLength = maxStringLength
        copy.allowSubTypes = allowSubTypes
        return copy
    }
}

// Enumeration Type Definition

/// Base type of an OptionSet DataType (UA Part 3 §8.40): a UInteger subtype
/// whose bits are named; the width limits the usable bit positions.
nonisolated enum OptionSetBaseType: String, CaseIterable, Identifiable, Sendable, Codable {
    case byte = "Byte"
    case uint16 = "UInt16"
    case uint32 = "UInt32"
    case uint64 = "UInt64"

    var id: String { rawValue }

    /// ns=0 DataType NodeId.
    var nodeId: String {
        switch self {
        case .byte: return "i=3"
        case .uint16: return "i=5"
        case .uint32: return "i=7"
        case .uint64: return "i=9"
        }
    }

    var bitWidth: Int {
        switch self {
        case .byte: return 8
        case .uint16: return 16
        case .uint32: return 32
        case .uint64: return 64
        }
    }
}

@MainActor
@Observable
final class EditableEnumeration: Identifiable {
    let id: UUID
    var name: String { didSet { noteNodeSetModelChange() } }
    var nodeId: String { didSet { noteNodeSetModelChange() } }
    var description: String { didSet { noteNodeSetModelChange() } }
    /// True for an OptionSet: each value is a bit position (0…bitWidth-1),
    /// not a mask. False for a regular Int32 enumeration.
    var isOptionSet: Bool {
        didSet {
            noteNodeSetModelChange()
            guard isOptionSet != oldValue else { return }
            // Keep the values valid for the new kind instead of exporting garbage.
            if isOptionSet { convertValuesToBits() }
        }
    }
    /// UInteger base type of an OptionSet (ignored for enumerations).
    var optionSetBaseType: OptionSetBaseType = .uint32 { didSet { noteNodeSetModelChange() } }
    var values: [EditableEnumValue] { didSet { noteNodeSetModelChange() } }

    /// Base DataType name (Int32 for an enumeration, the UInteger for an OptionSet).
    var baseType: String { isOptionSet ? optionSetBaseType.rawValue : "Int32" }

    init(
        id: UUID = UUID(),
        name: String = "NewEnum",
        nodeId: String = "",
        description: String = "",
        isOptionSet: Bool = false
    ) {
        self.id = id
        self.name = name
        self.nodeId = nodeId
        self.description = description
        self.isOptionSet = isOptionSet
        self.values = []
    }

    func addValue(_ value: EditableEnumValue) {
        values.append(value)
    }

    func removeValue(_ value: EditableEnumValue) {
        values.removeAll { $0.id == value.id }
    }

    /// Next value: the lowest free bit for an OptionSet (nil when all bits of
    /// the base type are used), else max + 1 within Int32 (nil at the limit).
    func generateNextValue() -> Int64? {
        if isOptionSet {
            let used = Set(values.map(\.value))
            return (0..<Int64(optionSetBaseType.bitWidth)).first { !used.contains($0) }
        }
        let highest = values.map(\.value).max() ?? -1
        guard highest < Int64(Int32.max) else { return nil }
        return max(highest + 1, 0)
    }

    /// Old projects stored OptionSet masks (1, 2, 4, …): turn single-bit masks
    /// into bit positions; 0 and multi-bit values are no bits and get the
    /// next free position.
    private func convertValuesToBits() {
        let width = Int64(optionSetBaseType.bitWidth)
        var used = Set<Int64>()
        let looksLikeMasks = !values.isEmpty && values.allSatisfy { $0.value > 0 && $0.value.nonzeroBitCount == 1 }
            && values.contains { $0.value >= 2 }
        for value in values {
            var bit = value.value
            if looksLikeMasks { bit = Int64(value.value.trailingZeroBitCount) }
            if bit < 0 || bit >= width || used.contains(bit) {
                bit = (0..<width).first { !used.contains($0) } ?? 0
            }
            used.insert(bit)
            value.value = bit
        }
    }
}

@MainActor
@Observable
final class EditableEnumValue: Identifiable {
    let id: UUID
    var name: String { didSet { noteNodeSetModelChange() } }
    var value: Int64 { didSet { noteNodeSetModelChange() } }
    var description: String { didSet { noteNodeSetModelChange() } }

    init(id: UUID = UUID(), name: String = "Value", value: Int64 = 0, description: String = "") {
        self.id = id
        self.name = name
        self.value = value
        self.description = description
    }
}

// Event Type Definition

/// The element types below export their `name` as BrowseName (in the model
/// namespace) and DisplayName, so what the editor and the list show is what
/// ends up in the NodeSet.

@MainActor
@Observable
final class EditableEventType: Identifiable {
    let id: UUID
    var name: String { didSet { noteNodeSetModelChange() } }
    var nodeId: String { didSet { noteNodeSetModelChange() } }
    var description: String { didSet { noteNodeSetModelChange() } }
    var isAbstract: Bool { didSet { noteNodeSetModelChange() } }
    /// Parent event type: a name of `StandardEventTypes.baseTypes` or the
    /// NodeId of another event type.
    var baseEventType: String { didSet { noteNodeSetModelChange() } }
    var properties: [EditableEventProperty] { didSet { noteNodeSetModelChange() } }
    var severity: UInt16 { didSet { noteNodeSetModelChange() } }

    var displayName: String { name }

    init(
        id: UUID = UUID(),
        name: String = "NewEventType",
        nodeId: String = "",
        baseEventType: String = "BaseEventType"
    ) {
        self.id = id
        self.name = name
        self.nodeId = nodeId
        self.description = ""
        self.isAbstract = false
        self.baseEventType = baseEventType
        self.properties = []
        self.severity = 500  // Default: Medium
    }

    func addProperty(_ property: EditableEventProperty) {
        properties.append(property)
    }

    func removeProperty(_ property: EditableEventProperty) {
        properties.removeAll { $0.id == property.id }
    }
}

@MainActor
@Observable
final class EditableEventProperty: Identifiable {
    let id: UUID
    /// NodeId of the exported Property node ("" = derived from the owner).
    var nodeId: String { didSet { noteNodeSetModelChange() } }
    var name: String { didSet { noteNodeSetModelChange() } }
    var dataType: String { didSet { noteNodeSetModelChange() } }
    var valueRank: Int { didSet { noteNodeSetModelChange() } }
    var description: String { didSet { noteNodeSetModelChange() } }
    var modellingRule: ModellingRule { didSet { noteNodeSetModelChange() } }

    init(id: UUID = UUID(), name: String = "Property", dataType: String = "String", nodeId: String = "") {
        self.id = id
        self.nodeId = nodeId
        self.name = name
        self.dataType = dataType
        self.valueRank = -1
        self.description = ""
        self.modellingRule = .mandatory
    }
}

// Alarm Condition Type

@MainActor
@Observable
final class EditableAlarmType: Identifiable {
    let id: UUID
    var name: String { didSet { noteNodeSetModelChange() } }
    var nodeId: String { didSet { noteNodeSetModelChange() } }
    var description: String { didSet { noteNodeSetModelChange() } }
    var baseAlarmType: AlarmBaseType { didSet { noteNodeSetModelChange() } }
    var isAbstract: Bool { didSet { noteNodeSetModelChange() } }

    // Runtime states of an alarm instance; no part of the type model (kept
    // for older projects, not exported).
    var enabledState: Bool { didSet { noteNodeSetModelChange() } }
    var activeState: Bool { didSet { noteNodeSetModelChange() } }
    /// Always given for alarms (AcknowledgeableConditionType has a mandatory
    /// AckedState and Acknowledge method); kept for older projects.
    var acknowledgeRequired: Bool { didSet { noteNodeSetModelChange() } }

    /// Exported as mandatory ConfirmedState and Confirm overrides.
    var confirmRequired: Bool { didSet { noteNodeSetModelChange() } }
    /// Exported as a Severity override with this default value.
    var severity: UInt16 { didSet { noteNodeSetModelChange() } }
    /// Exported as a mandatory SuppressedState override.
    var suppressionEnabled: Bool { didSet { noteNodeSetModelChange() } }
    /// Exported as a mandatory ShelvingState override.
    var shelvingEnabled: Bool { didSet { noteNodeSetModelChange() } }

    // Limits (for limit alarms): exported as HighHighLimit … LowLowLimit.
    var highHighLimit: Double? { didSet { noteNodeSetModelChange() } }
    var highLimit: Double? { didSet { noteNodeSetModelChange() } }
    var lowLimit: Double? { didSet { noteNodeSetModelChange() } }
    var lowLowLimit: Double? { didSet { noteNodeSetModelChange() } }

    // Custom properties
    var properties: [EditableEventProperty] { didSet { noteNodeSetModelChange() } }

    var displayName: String { name }

    init(id: UUID = UUID(), name: String = "NewAlarm", baseType: AlarmBaseType = .alarmConditionType) {
        self.id = id
        self.name = name
        self.nodeId = ""
        self.description = ""
        self.baseAlarmType = baseType
        self.isAbstract = false
        self.enabledState = true
        self.activeState = false
        self.acknowledgeRequired = true
        self.confirmRequired = false
        self.severity = 500
        self.suppressionEnabled = false
        self.shelvingEnabled = false
        self.properties = []
    }

    func removeProperty(_ property: EditableEventProperty) {
        properties.removeAll { $0.id == property.id }
    }

    nonisolated enum AlarmBaseType: String, CaseIterable, Codable, Sendable {
        case alarmConditionType = "AlarmConditionType"
        case discreteAlarmType = "DiscreteAlarmType"
        case offNormalAlarmType = "OffNormalAlarmType"
        case limitAlarmType = "LimitAlarmType"
        case exclusiveLimitAlarmType = "ExclusiveLimitAlarmType"
        case nonExclusiveLimitAlarmType = "NonExclusiveLimitAlarmType"
        case exclusiveLevelAlarmType = "ExclusiveLevelAlarmType"
        case exclusiveRateOfChangeAlarmType = "ExclusiveRateOfChangeAlarmType"
        case exclusiveDeviationAlarmType = "ExclusiveDeviationAlarmType"

        var description: String {
            switch self {
            case .alarmConditionType: return String(localized: "Base alarm condition")
            case .discreteAlarmType: return String(localized: "Discrete state alarm")
            case .offNormalAlarmType: return String(localized: "Off-normal state alarm")
            case .limitAlarmType: return String(localized: "Numeric limit alarm")
            case .exclusiveLimitAlarmType: return String(localized: "Exclusive limit alarm")
            case .nonExclusiveLimitAlarmType: return String(localized: "Non-exclusive limit alarm")
            case .exclusiveLevelAlarmType: return String(localized: "Level-based alarm")
            case .exclusiveRateOfChangeAlarmType: return String(localized: "Rate of change alarm")
            case .exclusiveDeviationAlarmType: return String(localized: "Deviation from setpoint alarm")
            }
        }

        /// ns=0 NodeId of the alarm type (verified against NodeIds.csv).
        var nodeId: String {
            switch self {
            case .alarmConditionType: return "i=2915"
            case .discreteAlarmType: return "i=10523"
            case .offNormalAlarmType: return "i=10637"
            case .limitAlarmType: return "i=2955"
            case .exclusiveLimitAlarmType: return "i=9341"
            case .nonExclusiveLimitAlarmType: return "i=9906"
            case .exclusiveLevelAlarmType: return "i=9482"
            case .exclusiveRateOfChangeAlarmType: return "i=9623"
            case .exclusiveDeviationAlarmType: return "i=9764"
            }
        }

        /// Subtypes of LimitAlarmType carry the four limit properties.
        var hasLimits: Bool {
            switch self {
            case .limitAlarmType, .exclusiveLimitAlarmType, .nonExclusiveLimitAlarmType,
                 .exclusiveLevelAlarmType, .exclusiveRateOfChangeAlarmType, .exclusiveDeviationAlarmType:
                return true
            case .alarmConditionType, .discreteAlarmType, .offNormalAlarmType:
                return false
            }
        }
    }
}

// State Machine Definition

@MainActor
@Observable
final class EditableStateMachine: Identifiable {
    let id: UUID
    var name: String { didSet { noteNodeSetModelChange() } }
    var nodeId: String { didSet { noteNodeSetModelChange() } }
    var description: String { didSet { noteNodeSetModelChange() } }
    var states: [EditableState] { didSet { noteNodeSetModelChange() } }
    var transitions: [EditableTransition] { didSet { noteNodeSetModelChange() } }
    var initialState: String { didSet { noteNodeSetModelChange() } }  // NodeId of initial state
    var isFinite: Bool { didSet { noteNodeSetModelChange() } }  // FiniteStateMachineType vs StateMachineType

    var displayName: String { name }

    init(id: UUID = UUID(), name: String = "NewStateMachine") {
        self.id = id
        self.name = name
        self.nodeId = ""
        self.description = ""
        self.states = []
        self.transitions = []
        self.initialState = ""
        self.isFinite = true
    }

    /// Add a state; the first state becomes the initial state. Assign the
    /// state's NodeId before adding it.
    func addState(_ state: EditableState) {
        states.append(state)
        if states.count == 1 {
            state.isInitial = true
            initialState = state.nodeId
        }
    }

    func addTransition(_ transition: EditableTransition) {
        transitions.append(transition)
    }

    /// Remove a state and the transitions that start or end in it.
    /// Returns the removed transitions.
    @discardableResult
    func removeState(_ state: EditableState) -> [EditableTransition] {
        states.removeAll { $0.id == state.id }
        let affected = transitions.filter { !state.nodeId.isEmpty && ($0.fromState == state.nodeId || $0.toState == state.nodeId) }
        if !affected.isEmpty {
            let ids = Set(affected.map(\.id))
            transitions.removeAll { ids.contains($0.id) }
        }
        if initialState == state.nodeId || state.isInitial {
            let next = states.first
            next?.isInitial = true
            initialState = next?.nodeId ?? ""
        }
        return affected
    }

    func removeTransition(_ transition: EditableTransition) {
        transitions.removeAll { $0.id == transition.id }
    }

    /// The initial state: the flagged one, else the one `initialState` names.
    var effectiveInitialState: EditableState? {
        states.first { $0.isInitial } ?? states.first { !initialState.isEmpty && $0.nodeId == initialState }
    }
}

@MainActor
@Observable
final class EditableState: Identifiable {
    let id: UUID
    var name: String { didSet { noteNodeSetModelChange() } }
    var nodeId: String { didSet { noteNodeSetModelChange() } }
    var stateNumber: UInt32 { didSet { noteNodeSetModelChange() } }
    var description: String { didSet { noteNodeSetModelChange() } }
    var isInitial: Bool { didSet { noteNodeSetModelChange() } }
    var isFinal: Bool { didSet { noteNodeSetModelChange() } }

    // Sub-state machine support
    var hasSubStateMachine: Bool { didSet { noteNodeSetModelChange() } }
    var subStateMachineNodeId: String { didSet { noteNodeSetModelChange() } }

    init(id: UUID = UUID(), name: String = "State", stateNumber: UInt32 = 0) {
        self.id = id
        self.name = name
        self.nodeId = ""
        self.stateNumber = stateNumber
        self.description = ""
        self.isInitial = false
        self.isFinal = false
        self.hasSubStateMachine = false
        self.subStateMachineNodeId = ""
    }
}

@MainActor
@Observable
final class EditableTransition: Identifiable {
    let id: UUID
    var name: String { didSet { noteNodeSetModelChange() } }
    var nodeId: String { didSet { noteNodeSetModelChange() } }
    var transitionNumber: UInt32 { didSet { noteNodeSetModelChange() } }
    var fromState: String { didSet { noteNodeSetModelChange() } }  // NodeId
    var toState: String { didSet { noteNodeSetModelChange() } }    // NodeId
    var description: String { didSet { noteNodeSetModelChange() } }
    var hasCause: String { didSet { noteNodeSetModelChange() } }   // Method or event that triggers transition
    var hasEffect: String { didSet { noteNodeSetModelChange() } }  // Event raised by the transition

    init(id: UUID = UUID(), name: String = "Transition", from: String = "", to: String = "") {
        self.id = id
        self.name = name
        self.nodeId = ""
        self.transitionNumber = 0
        self.fromState = from
        self.toState = to
        self.description = ""
        self.hasCause = ""
        self.hasEffect = ""
    }
}

// Program (IEC 61131-3)

@MainActor
@Observable
final class EditableProgram: Identifiable {
    let id: UUID
    var name: String { didSet { noteNodeSetModelChange() } }
    var nodeId: String { didSet { noteNodeSetModelChange() } }
    var description: String { didSet { noteNodeSetModelChange() } }
    var programType: ProgramType { didSet { noteNodeSetModelChange() } }

    // Program variables (input / output are exported as components;
    // in-out and local variables have no standard mapping).
    var inputVariables: [EditableProgramVariable] { didSet { noteNodeSetModelChange() } }
    var outputVariables: [EditableProgramVariable] { didSet { noteNodeSetModelChange() } }
    var inOutVariables: [EditableProgramVariable] { didSet { noteNodeSetModelChange() } }
    var localVariables: [EditableProgramVariable] { didSet { noteNodeSetModelChange() } }

    // Control methods of ProgramStateMachineType (exported as mandatory
    // overrides for programs). `hasStopMethod` is the spec's Halt.
    var hasStartMethod: Bool { didSet { noteNodeSetModelChange() } }
    var hasStopMethod: Bool { didSet { noteNodeSetModelChange() } }
    var hasSuspendMethod: Bool { didSet { noteNodeSetModelChange() } }
    var hasResumeMethod: Bool { didSet { noteNodeSetModelChange() } }
    var hasResetMethod: Bool { didSet { noteNodeSetModelChange() } }

    // Runtime state (documentation only)
    var currentState: ProgramState { didSet { noteNodeSetModelChange() } }

    var displayName: String { name }

    init(id: UUID = UUID(), name: String = "NewProgram", programType: ProgramType = .program) {
        self.id = id
        self.name = name
        self.nodeId = ""
        self.description = ""
        self.programType = programType
        self.inputVariables = []
        self.outputVariables = []
        self.inOutVariables = []
        self.localVariables = []
        self.hasStartMethod = true
        self.hasStopMethod = true
        self.hasSuspendMethod = false
        self.hasResumeMethod = false
        self.hasResetMethod = true
        self.currentState = .ready
    }

    nonisolated enum ProgramType: String, CaseIterable, Codable, Sendable {
        case program = "Program"
        case functionBlock = "FunctionBlock"
        case function = "Function"

        var iconName: String {
            switch self {
            case .program: return "play.rectangle"
            case .functionBlock: return "square.stack.3d.up"
            case .function: return "function"
            }
        }
    }

    nonisolated enum ProgramState: String, CaseIterable, Codable, Sendable {
        case ready = "Ready"
        case running = "Running"
        case suspended = "Suspended"
        case halted = "Halted"
    }
}

@MainActor
@Observable
final class EditableProgramVariable: Identifiable {
    let id: UUID
    /// NodeId of the exported variable node ("" = derived from the owner).
    var nodeId: String { didSet { noteNodeSetModelChange() } }
    var name: String { didSet { noteNodeSetModelChange() } }
    var dataType: String { didSet { noteNodeSetModelChange() } }
    var valueRank: Int { didSet { noteNodeSetModelChange() } }
    var initialValue: String { didSet { noteNodeSetModelChange() } }
    var description: String { didSet { noteNodeSetModelChange() } }
    var retain: Bool { didSet { noteNodeSetModelChange() } }  // Retain value across program restarts

    init(id: UUID = UUID(), name: String = "Var", dataType: String = "Int32", nodeId: String = "") {
        self.id = id
        self.nodeId = nodeId
        self.name = name
        self.dataType = dataType
        self.valueRank = -1
        self.initialValue = ""
        self.description = ""
        self.retain = false
    }
}

// Interface Type

@MainActor
@Observable
final class EditableInterface: Identifiable {
    let id: UUID
    var name: String { didSet { noteNodeSetModelChange() } }
    var nodeId: String { didSet { noteNodeSetModelChange() } }
    var description: String { didSet { noteNodeSetModelChange() } }
    var isAbstract: Bool { didSet { noteNodeSetModelChange() } }
    /// NodeIds of parent interfaces; the first one is the supertype.
    var baseInterfaces: [String] { didSet { noteNodeSetModelChange() } }
    var properties: [EditableInterfaceProperty] { didSet { noteNodeSetModelChange() } }
    var methods: [EditableInterfaceMethod] { didSet { noteNodeSetModelChange() } }

    var displayName: String { name }

    init(id: UUID = UUID(), name: String = "INewInterface") {
        self.id = id
        self.name = name
        self.nodeId = ""
        self.description = ""
        self.isAbstract = true
        self.baseInterfaces = []
        self.properties = []
        self.methods = []
    }
}

@MainActor
@Observable
final class EditableInterfaceProperty: Identifiable {
    let id: UUID
    /// NodeId of the exported Property node ("" = derived from the owner).
    var nodeId: String { didSet { noteNodeSetModelChange() } }
    var name: String { didSet { noteNodeSetModelChange() } }
    var dataType: String { didSet { noteNodeSetModelChange() } }
    var valueRank: Int { didSet { noteNodeSetModelChange() } }
    var accessLevel: UInt8 { didSet { noteNodeSetModelChange() } }
    var modellingRule: ModellingRule { didSet { noteNodeSetModelChange() } }

    init(id: UUID = UUID(), name: String = "Property", dataType: String = "String", nodeId: String = "") {
        self.id = id
        self.nodeId = nodeId
        self.name = name
        self.dataType = dataType
        self.valueRank = -1
        self.accessLevel = 3  // Read + Write
        self.modellingRule = .mandatory
    }
}

@MainActor
@Observable
final class EditableInterfaceMethod: Identifiable {
    let id: UUID
    /// NodeId of the exported Method node ("" = derived from the owner).
    var nodeId: String { didSet { noteNodeSetModelChange() } }
    var name: String { didSet { noteNodeSetModelChange() } }
    var description: String { didSet { noteNodeSetModelChange() } }
    var inputArguments: [EditableMethodArgument] { didSet { noteNodeSetModelChange() } }
    var outputArguments: [EditableMethodArgument] { didSet { noteNodeSetModelChange() } }
    var modellingRule: ModellingRule { didSet { noteNodeSetModelChange() } }

    init(id: UUID = UUID(), name: String = "Method", nodeId: String = "") {
        self.id = id
        self.nodeId = nodeId
        self.name = name
        self.description = ""
        self.inputArguments = []
        self.outputArguments = []
        self.modellingRule = .mandatory
    }
}

@MainActor
@Observable
final class EditableMethodArgument: Identifiable {
    let id: UUID
    var name: String { didSet { noteNodeSetModelChange() } }
    var dataType: String { didSet { noteNodeSetModelChange() } }
    var valueRank: Int { didSet { noteNodeSetModelChange() } }
    var description: String { didSet { noteNodeSetModelChange() } }

    init(id: UUID = UUID(), name: String = "Arg", dataType: String = "String") {
        self.id = id
        self.name = name
        self.dataType = dataType
        self.valueRank = -1
        self.description = ""
    }
}

// Access Control

@MainActor
@Observable
final class EditableAccessRestrictions: Identifiable {
    let id = UUID()
    var nodeId: String

    // Access Level bits
    var currentRead: Bool
    var currentWrite: Bool
    var historyRead: Bool
    var historyWrite: Bool
    var semanticChange: Bool
    var statusWrite: Bool
    var timestampWrite: Bool

    // Role-based permissions
    var rolePermissions: [EditableRolePermission]

    var writeMaskAccessLevel: Bool
    var writeMaskArrayDimensions: Bool
    var writeMaskBrowseName: Bool
    var writeMaskContainsNoLoops: Bool
    var writeMaskDataType: Bool
    var writeMaskDescription: Bool
    var writeMaskDisplayName: Bool
    var writeMaskEventNotifier: Bool
    var writeMaskExecutable: Bool
    var writeMaskHistorizing: Bool
    var writeMaskInverseName: Bool
    var writeMaskIsAbstract: Bool
    var writeMaskMinimumSamplingInterval: Bool
    var writeMaskNodeClass: Bool
    var writeMaskNodeId: Bool
    var writeMaskSymmetric: Bool
    var writeMaskUserAccessLevel: Bool
    var writeMaskUserExecutable: Bool
    var writeMaskUserWriteMask: Bool
    var writeMaskValueRank: Bool
    var writeMaskWriteMask: Bool
    var writeMaskValue: Bool

    init(nodeId: String = "") {
        self.nodeId = nodeId
        self.currentRead = true
        self.currentWrite = false
        self.historyRead = false
        self.historyWrite = false
        self.semanticChange = false
        self.statusWrite = false
        self.timestampWrite = false
        self.rolePermissions = []

        // Default write mask - all false
        self.writeMaskAccessLevel = false
        self.writeMaskArrayDimensions = false
        self.writeMaskBrowseName = false
        self.writeMaskContainsNoLoops = false
        self.writeMaskDataType = false
        self.writeMaskDescription = false
        self.writeMaskDisplayName = false
        self.writeMaskEventNotifier = false
        self.writeMaskExecutable = false
        self.writeMaskHistorizing = false
        self.writeMaskInverseName = false
        self.writeMaskIsAbstract = false
        self.writeMaskMinimumSamplingInterval = false
        self.writeMaskNodeClass = false
        self.writeMaskNodeId = false
        self.writeMaskSymmetric = false
        self.writeMaskUserAccessLevel = false
        self.writeMaskUserExecutable = false
        self.writeMaskUserWriteMask = false
        self.writeMaskValueRank = false
        self.writeMaskWriteMask = false
        self.writeMaskValue = false
    }

    var accessLevelByte: UInt8 {
        var level: UInt8 = 0
        if currentRead { level |= 0x01 }
        if currentWrite { level |= 0x02 }
        if historyRead { level |= 0x04 }
        if historyWrite { level |= 0x08 }
        if semanticChange { level |= 0x10 }
        if statusWrite { level |= 0x20 }
        if timestampWrite { level |= 0x40 }
        return level
    }
}

@MainActor
@Observable
final class EditableRolePermission: Identifiable {
    let id = UUID()
    var roleId: String
    var roleName: String

    // Permissions
    var browse: Bool
    var readRolePermissions: Bool
    var writeAttribute: Bool
    var writeRolePermissions: Bool
    var writeHistorizing: Bool
    var read: Bool
    var write: Bool
    var readHistory: Bool
    var insertHistory: Bool
    var modifyHistory: Bool
    var deleteHistory: Bool
    var receiveEvents: Bool
    var call: Bool
    var addReference: Bool
    var removeReference: Bool
    var deleteNode: Bool
    var addNode: Bool

    init(roleName: String = "Anonymous") {
        self.roleId = ""
        self.roleName = roleName
        self.browse = true
        self.readRolePermissions = false
        self.writeAttribute = false
        self.writeRolePermissions = false
        self.writeHistorizing = false
        self.read = true
        self.write = false
        self.readHistory = false
        self.insertHistory = false
        self.modifyHistory = false
        self.deleteHistory = false
        self.receiveEvents = true
        self.call = false
        self.addReference = false
        self.removeReference = false
        self.deleteNode = false
        self.addNode = false
    }
}

// Historical Data Configuration

@MainActor
@Observable
final class EditableHistoricalConfig: Identifiable {
    let id = UUID()
    var nodeId: String

    // Basic historical settings
    var historizing: Bool
    var accessHistoryDataCapability: Bool
    var accessHistoryEventsCapability: Bool
    var insertDataCapability: Bool
    var replaceDataCapability: Bool
    var updateDataCapability: Bool
    var deleteRawCapability: Bool
    var deleteAtTimeCapability: Bool
    var insertEventCapability: Bool
    var replaceEventCapability: Bool
    var updateEventCapability: Bool
    var deleteEventCapability: Bool
    var insertAnnotationCapability: Bool

    // Aggregation
    var aggregateConfiguration: EditableAggregateConfig?

    // Stepped interpolation
    var stepped: Bool

    // Max time interval for archive
    var maxTimeInterval: Double
    var minTimeInterval: Double

    // Treatment of status codes
    var treatUncertainAsBad: Bool
    var percentDataBad: UInt8
    var percentDataGood: UInt8
    var useSlopedExtrapolation: Bool

    init(nodeId: String = "") {
        self.nodeId = nodeId
        self.historizing = true
        self.accessHistoryDataCapability = true
        self.accessHistoryEventsCapability = false
        self.insertDataCapability = false
        self.replaceDataCapability = false
        self.updateDataCapability = false
        self.deleteRawCapability = false
        self.deleteAtTimeCapability = false
        self.insertEventCapability = false
        self.replaceEventCapability = false
        self.updateEventCapability = false
        self.deleteEventCapability = false
        self.insertAnnotationCapability = false
        self.stepped = false
        self.maxTimeInterval = 0
        self.minTimeInterval = 0
        self.treatUncertainAsBad = true
        self.percentDataBad = 100
        self.percentDataGood = 100
        self.useSlopedExtrapolation = false
    }
}

@MainActor
@Observable
final class EditableAggregateConfig: Identifiable {
    let id = UUID()
    var treatUncertainAsBad: Bool
    var percentDataBad: UInt8
    var percentDataGood: UInt8
    var useSlopedExtrapolation: Bool

    init() {
        self.treatUncertainAsBad = true
        self.percentDataBad = 100
        self.percentDataGood = 100
        self.useSlopedExtrapolation = false
    }
}

// Modelling Rule

nonisolated enum ModellingRule: String, CaseIterable, Codable, Sendable {
    case mandatory = "Mandatory"
    case optional = "Optional"
    case mandatoryPlaceholder = "MandatoryPlaceholder"
    case optionalPlaceholder = "OptionalPlaceholder"
    case exposesItsArray = "ExposesItsArray"

    var nodeId: String {
        // Verified against OPC UA Part 3 / NodeIds.csv (open62541 namespace 0):
        //   Mandatory             = i=78
        //   Optional              = i=80
        //   ExposesItsArray       = i=83
        //   MandatoryPlaceholder  = i=11508
        //   OptionalPlaceholder   = i=11509
        switch self {
        case .mandatory: return "i=78"
        case .optional: return "i=80"
        case .mandatoryPlaceholder: return "i=11508"
        case .optionalPlaceholder: return "i=11509"
        case .exposesItsArray: return "i=83"
        }
    }

    /// The rule the exporter writes (HasModellingRule target).
    var nodeSetRule: NodeSetModellingRule {
        switch self {
        case .mandatory: return .mandatory
        case .optional: return .optional
        case .mandatoryPlaceholder: return .mandatoryPlaceholder
        case .optionalPlaceholder: return .optionalPlaceholder
        case .exposesItsArray: return .exposesItsArray
        }
    }

    var description: String {
        switch self {
        case .mandatory: return String(localized: "Must be present in all instances")
        case .optional: return String(localized: "May be present in instances")
        case .mandatoryPlaceholder: return String(localized: "At least one instance must be created")
        case .optionalPlaceholder: return String(localized: "Instances may be created")
        case .exposesItsArray: return String(localized: "Exposes array elements as nodes")
        }
    }

    var color: Color {
        switch self {
        case .mandatory: return .red
        case .optional: return .orange
        case .mandatoryPlaceholder: return .purple
        case .optionalPlaceholder: return .blue
        case .exposesItsArray: return .green
        }
    }
}

// Standard Event Types

nonisolated enum StandardEventTypes {
    /// ns=0 event types offered as supertypes, with their NodeIds
    /// (verified against NodeIds.csv). Picker and export share this table.
    static let all: [(name: String, nodeId: String)] = [
        ("BaseEventType", "i=2041"),
        ("AuditEventType", "i=2052"),
        ("AuditSecurityEventType", "i=2058"),
        ("AuditChannelEventType", "i=2059"),
        ("AuditOpenSecureChannelEventType", "i=2060"),
        ("AuditSessionEventType", "i=2069"),
        ("AuditCreateSessionEventType", "i=2071"),
        ("AuditActivateSessionEventType", "i=2075"),
        ("AuditCancelEventType", "i=2078"),
        ("AuditCertificateEventType", "i=2080"),
        ("AuditNodeManagementEventType", "i=2090"),
        ("AuditAddNodesEventType", "i=2091"),
        ("AuditDeleteNodesEventType", "i=2093"),
        ("AuditAddReferencesEventType", "i=2095"),
        ("AuditDeleteReferencesEventType", "i=2097"),
        ("AuditUpdateEventType", "i=2099"),
        ("AuditWriteUpdateEventType", "i=2100"),
        ("AuditHistoryUpdateEventType", "i=2104"),
        ("AuditUpdateMethodEventType", "i=2127"),
        ("SystemEventType", "i=2130"),
        ("DeviceFailureEventType", "i=2131"),
        ("SystemStatusChangeEventType", "i=11446"),
        ("BaseModelChangeEventType", "i=2132"),
        ("GeneralModelChangeEventType", "i=2133"),
        ("SemanticChangeEventType", "i=2738"),
        ("EventQueueOverflowEventType", "i=3035"),
        ("ProgressEventType", "i=11436"),
        ("TransitionEventType", "i=2311"),
        ("ProgramTransitionEventType", "i=2378"),
        ("ConditionType", "i=2782"),
        ("DialogConditionType", "i=2830"),
        ("AcknowledgeableConditionType", "i=2881"),
        ("AlarmConditionType", "i=2915")
    ]

    static let baseTypes: [String] = all.map(\.name)

    private static let nodeIdsByName: [String: String] =
        Dictionary(all.map { ($0.name, $0.nodeId) }, uniquingKeysWith: { first, _ in first })

    /// NodeId of a standard event type name; nil for unknown names.
    static func nodeId(forName name: String) -> String? { nodeIdsByName[name] }
}

// Standard Reference Types

struct StandardReferenceTypes {
    static let all: [(name: String, nodeId: String, description: String)] = [
        ("References", "i=31", "Abstract base reference"),
        ("NonHierarchicalReferences", "i=32", "References that don't form hierarchy"),
        ("HierarchicalReferences", "i=33", "References that form hierarchy"),
        ("HasChild", "i=34", "Abstract hierarchical reference"),
        ("Organizes", "i=35", "Organizes nodes (folders)"),
        ("HasEventSource", "i=36", "Event source reference"),
        ("HasModellingRule", "i=37", "Links to modelling rule"),
        ("HasEncoding", "i=38", "Links to encoding"),
        ("HasDescription", "i=39", "Links to description"),
        ("HasTypeDefinition", "i=40", "Links instance to type"),
        ("GeneratesEvent", "i=41", "Event generation reference"),
        ("AlwaysGeneratesEvent", "i=3065", "Always generates event"),
        ("Aggregates", "i=44", "Aggregation reference"),
        ("HasSubtype", "i=45", "Type inheritance"),
        ("HasProperty", "i=46", "Property reference"),
        ("HasComponent", "i=47", "Component reference"),
        ("HasNotifier", "i=48", "Notifier reference"),
        ("HasOrderedComponent", "i=49", "Ordered component"),
        ("FromState", "i=51", "State machine from state"),
        ("ToState", "i=52", "State machine to state"),
        ("HasCause", "i=53", "Transition cause"),
        ("HasEffect", "i=54", "Transition effect"),
        ("HasHistoricalConfiguration", "i=56", "Historical config reference"),
        ("HasTrueSubState", "i=9004", "True sub-state"),
        ("HasFalseSubState", "i=9005", "False sub-state"),
        ("HasCondition", "i=9006", "Condition reference"),
        ("HasInterface", "i=17603", "Interface implementation"),
        ("HasAddIn", "i=17604", "AddIn reference")
    ]
}

// Companion Specifications

struct CompanionSpecification: Identifiable {
    /// Stable identity (two entries for the same model never share a row).
    var id: String { namespaceUri }
    let name: String
    let namespaceUri: String
    let version: String
    /// Localized short description (shown in the companion spec list).
    let description: LocalizedStringResource
    let fileName: String

    static let commonSpecs: [CompanionSpecification] = [
        CompanionSpecification(
            name: "OPC UA DI",
            namespaceUri: "http://opcfoundation.org/UA/DI/",
            version: "1.04.0",
            description: "Devices and Integration",
            fileName: "Opc.Ua.Di.NodeSet2.xml"
        ),
        CompanionSpecification(
            name: "PLCopen",
            namespaceUri: "http://PLCopen.org/OpcUa/IEC61131-3/",
            version: "1.02",
            description: "IEC 61131-3 Programs",
            fileName: "Opc.Ua.PLCopen.NodeSet2.xml"
        ),
        CompanionSpecification(
            name: "ISA-95",
            namespaceUri: "http://www.OPCFoundation.org/UA/2013/01/ISA95/",
            version: "1.00",
            description: "Enterprise-Control System Integration",
            fileName: "Opc.Ua.ISA95.NodeSet2.xml"
        ),
        CompanionSpecification(
            name: "PackML",
            namespaceUri: "http://opcfoundation.org/UA/PackML/",
            version: "1.01",
            description: "Packaging Machine Language",
            fileName: "Opc.Ua.PackML.NodeSet2.xml"
        ),
        CompanionSpecification(
            name: "Robotics",
            namespaceUri: "http://opcfoundation.org/UA/Robotics/",
            version: "1.01",
            description: "Robotics Information Model",
            fileName: "Opc.Ua.Robotics.NodeSet2.xml"
        ),
        CompanionSpecification(
            name: "Machinery",
            namespaceUri: "http://opcfoundation.org/UA/Machinery/",
            version: "1.01",
            description: "Machinery Information Model",
            fileName: "Opc.Ua.Machinery.NodeSet2.xml"
        ),
        CompanionSpecification(
            name: "AutoID",
            namespaceUri: "http://opcfoundation.org/UA/AutoID/",
            version: "1.01",
            description: "Automatic Identification",
            fileName: "Opc.Ua.AutoID.NodeSet2.xml"
        ),
        CompanionSpecification(
            name: "MDIS",
            namespaceUri: "http://opcfoundation.org/UA/MDIS/",
            version: "1.02",
            description: "Marine Data Information System",
            fileName: "Opc.Ua.MDIS.NodeSet2.xml"
        ),
        CompanionSpecification(
            name: "CNC Systems",
            namespaceUri: "http://opcfoundation.org/UA/CNC/",
            version: "1.02",
            description: "CNC Machine Information Model",
            fileName: "Opc.Ua.CNC.NodeSet2.xml"
        ),
        CompanionSpecification(
            name: "Woodworking",
            namespaceUri: "http://opcfoundation.org/UA/Woodworking/",
            version: "1.00",
            description: "Woodworking Machines",
            fileName: "Opc.Ua.Woodworking.NodeSet2.xml"
        )
    ]
}
