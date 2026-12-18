//
//  NodeSetProject+Export.swift
//  OPC_player
//
//  Lowering of a Professional-Editor project into plain NodeSet nodes:
//  structures, enumerations and option sets become DataTypes, event and
//  alarm types ObjectTypes with their property overrides, state machines
//  ObjectTypes with states and transitions, programs ObjectTypes with their
//  variables and control methods, interfaces BaseInterfaceType subtypes with
//  their members. Everything the editors show ends up in the export.
//  Author: Lucas Abdulwahed
//

import Foundation

extension NodeSetProject {

    /// The project as NodeSet. With `embeddingModel` the modeled elements are
    /// stored in `<Extensions>`, so opening the saved file restores them
    /// (instead of plain nodes).
    func toEditableNodeSet(embeddingModel: Bool = true) -> EditableNodeSet {
        // Only new objects are built: no edit of the project to report.
        NodeSetChangeTracker.shared.ignoringChanges { makeEditableNodeSet(embeddingModel: embeddingModel) }
    }

    private func makeEditableNodeSet(embeddingModel: Bool) -> EditableNodeSet {
        let nodeSet = EditableNodeSet(name: name, namespaceUri: namespaceUri, version: version)
        nodeSet.publicationDate = publicationDate
        nodeSet.namespaceUris = namespaceUris.enumerated().map { EditableNamespace(index: $0.offset, uri: $0.element) }
        nodeSet.modelNamespaceIndex = modelNamespaceIndex
        nodeSet.aliases = aliases
        nodeSet.additionalModels = additionalModels
        nodeSet.modelExtraAttributes = modelExtraAttributes

        let lowered = lowerModel()
        nodeSet.nodes = allGenericNodes + lowered
        nodeSet.requiredModels = requiredModels
        if embeddingModel && hasModeledContent {
            var model = modelSnapshot()
            model.exportedNodes = Dictionary(lowered.map { ($0.nodeId, $0.browseName) },
                                             uniquingKeysWith: { first, _ in first })
            nodeSet.extensionsXml = NodeSetProjectArchive.embed(model, into: extensionsXml)
        } else {
            nodeSet.extensionsXml = extensionsXml
        }
        // Reseed so the exported set's generator continues past its highest id.
        nodeSet.reseedNodeIdCounter()
        return nodeSet
    }

    /// True when the project has elements a plain NodeSet cannot express
    /// (or dependencies to remember).
    var hasModeledContent: Bool {
        !structures.isEmpty || !enumerations.isEmpty || !optionSets.isEmpty || !eventTypes.isEmpty
            || !alarmTypes.isEmpty || !stateMachines.isEmpty || !programs.isEmpty || !interfaces.isEmpty
            || !dependencies.isEmpty
    }

    // Lowering

    /// Nodes of all modeled elements (with their children).
    func lowerModel() -> [EditableNode] {
        var nodes: [EditableNode] = []
        for structure in structures { nodes.append(lower(structure)) }
        for enumeration in enumerations + optionSets { nodes.append(lower(enumeration)) }
        for event in eventTypes { nodes += lower(event) }
        for alarm in alarmTypes { nodes += lower(alarm) }
        for sm in stateMachines { nodes += lower(sm) }
        for program in programs { nodes += lower(program) }
        for interface in interfaces { nodes += lower(interface) }
        return nodes
    }

    /// Supertype of a structure: Union for unions, else the base type
    /// (another structure of the project, a NodeId, or Structure).
    func structureSupertype(_ structure: EditableStructuredDataType) -> String {
        if structure.isUnion { return "i=12756" }
        let base = structure.baseType.trimmingCharacters(in: .whitespaces)
        switch base {
        case "", "Structure": return "i=22"
        case "Union": return "i=12756"
        default:
            if let other = structures.first(where: { $0.id != structure.id && ($0.name == base || $0.nodeId == base) }) {
                return other.nodeId
            }
            if NodeSetStandardIds.isNodeId(base) { return base }
            return "i=22"
        }
    }

    /// Supertype of an event type: a standard event type by name, another
    /// event type of the project (name or NodeId), or a NodeId.
    func eventSupertype(_ event: EditableEventType) -> String? {
        let base = event.baseEventType.trimmingCharacters(in: .whitespaces)
        if let standard = StandardEventTypes.nodeId(forName: base) { return standard }
        if let other = eventTypes.first(where: { $0.id != event.id && ($0.name == base || $0.nodeId == base) }) {
            return other.nodeId
        }
        if NodeSetStandardIds.isNodeId(base) { return base }
        return nil
    }

    private func lower(_ structure: EditableStructuredDataType) -> EditableNode {
        let node = EditableNode(nodeId: structure.nodeId, browseName: modelBrowseName(structure.name),
                                displayName: structure.name, nodeClass: .dataType)
        node.nodeDescription = structure.description
        node.isAbstract = structure.isAbstract
        node.isUnion = structure.isUnion
        // Copy the modeled fields so the exporter emits a populated <Definition>.
        node.structureFields = structure.fields.map { f in
            StructureField(name: f.name, dataType: f.dataType, valueRank: f.valueRank,
                           arrayDimensions: f.arrayDimensions,
                           // IsOptional has no meaning in a union (UA Part 3 §8.48).
                           isOptional: structure.isUnion ? false : f.isOptional,
                           fieldDescription: f.description)
        }
        node.references.append(EditableReference(referenceType: "HasSubtype", isForward: false,
                                                 targetNodeId: structureSupertype(structure)))
        return node
    }

    private func lower(_ enumType: EditableEnumeration) -> EditableNode {
        let node = EditableNode(nodeId: enumType.nodeId, browseName: modelBrowseName(enumType.name),
                                displayName: enumType.name, nodeClass: .dataType)
        node.nodeDescription = enumType.description
        // Copy the modeled values so the exporter emits the <Definition>
        // and EnumStrings / EnumValues (enumeration) or OptionSetValues.
        node.enumValues = enumType.values.map { v in
            EnumValueEntry(name: v.name, value: v.value, valueDescription: v.description)
        }
        node.isOptionSet = enumType.isOptionSet
        // An OptionSet is a subtype of its UInteger base type (UA Part 3 §8.40),
        // an enumeration a subtype of Enumeration (i=29).
        node.references.append(EditableReference(
            referenceType: "HasSubtype", isForward: false,
            targetNodeId: enumType.isOptionSet ? enumType.optionSetBaseType.nodeId : "i=29"))
        return node
    }

    private func lower(_ event: EditableEventType) -> [EditableNode] {
        let node = typeNode(event.nodeId, name: event.name, description: event.description,
                            isAbstract: event.isAbstract, supertype: eventSupertype(event) ?? "i=2041")
        var nodes = [node]
        nodes.append(standardProperty("Severity", of: event.nodeId, dataType: "UInt16",
                                      value: String(event.severity)))
        nodes += event.properties.map { lowerProperty($0, of: event.nodeId) }
        return nodes
    }

    private func lower(_ alarm: EditableAlarmType) -> [EditableNode] {
        let node = typeNode(alarm.nodeId, name: alarm.name, description: alarm.description,
                            isAbstract: alarm.isAbstract, supertype: alarm.baseAlarmType.nodeId)
        var nodes = [node]
        nodes.append(standardProperty("Severity", of: alarm.nodeId, dataType: "UInt16",
                                      value: String(alarm.severity)))
        if alarm.baseAlarmType.hasLimits {
            let limits: [(String, Double?)] = [("HighHighLimit", alarm.highHighLimit), ("HighLimit", alarm.highLimit),
                                               ("LowLimit", alarm.lowLimit), ("LowLowLimit", alarm.lowLowLimit)]
            for (limitName, value) in limits {
                guard let value else { continue }
                nodes.append(standardProperty(limitName, of: alarm.nodeId, dataType: "Double", value: String(value)))
            }
        }
        if alarm.confirmRequired {
            nodes += twoStateVariable("ConfirmedState", of: alarm.nodeId)
            let confirm = standardChild(EditableNode(nodeId: NodeSetExporter.derivedNodeId(for: alarm.nodeId, suffix: "Confirm"),
                                                     browseName: "Confirm", displayName: "Confirm", nodeClass: .method),
                                        of: alarm.nodeId, referenceType: "HasComponent")
            confirm.methodDeclarationId = "i=9113"  // AcknowledgeableConditionType.Confirm
            confirm.inputArguments = [EditableArgument(name: "EventId", dataType: "ByteString"),
                                      EditableArgument(name: "Comment", dataType: "LocalizedText")]
            nodes.append(confirm)
        }
        if alarm.suppressionEnabled {
            nodes += twoStateVariable("SuppressedState", of: alarm.nodeId)
        }
        if alarm.shelvingEnabled {
            let shelving = standardChild(EditableNode(nodeId: NodeSetExporter.derivedNodeId(for: alarm.nodeId, suffix: "ShelvingState"),
                                                      browseName: "ShelvingState", displayName: "ShelvingState",
                                                      nodeClass: .object),
                                         of: alarm.nodeId, referenceType: "HasComponent")
            shelving.setTypeDefinition("i=2929")  // ShelvedStateMachineType
            nodes.append(shelving)
        }
        nodes += alarm.properties.map { lowerProperty($0, of: alarm.nodeId) }
        return nodes
    }

    private func lower(_ sm: EditableStateMachine) -> [EditableNode] {
        let smNode = typeNode(sm.nodeId, name: sm.name, description: sm.description, isAbstract: false,
                              supertype: sm.isFinite ? "i=2771" : "i=2299") // FiniteStateMachineType / StateMachineType
        var nodes = [smNode]
        let initial = sm.effectiveInitialState
        for state in sm.states where !state.nodeId.isEmpty {
            let stateNode = EditableNode(nodeId: state.nodeId, browseName: modelBrowseName(state.name),
                                         displayName: state.name, nodeClass: .object)
            stateNode.nodeDescription = state.description
            stateNode.parentNodeId = sm.nodeId
            // InitialStateType for the initial state, StateType otherwise.
            stateNode.setTypeDefinition(state.id == initial?.id ? "i=2309" : "i=2307")
            stateNode.references.append(EditableReference(referenceType: "HasComponent", isForward: false,
                                                          targetNodeId: sm.nodeId))
            if state.hasSubStateMachine && !state.subStateMachineNodeId.isEmpty {
                stateNode.references.append(EditableReference(referenceType: "HasSubStateMachine", isForward: true,
                                                              targetNodeId: state.subStateMachineNodeId))
            }
            nodes.append(stateNode)
            nodes.append(numberProperty("StateNumber", of: state.nodeId, value: state.stateNumber))
        }
        for transition in sm.transitions where !transition.nodeId.isEmpty {
            let transNode = EditableNode(nodeId: transition.nodeId, browseName: modelBrowseName(transition.name),
                                         displayName: transition.name, nodeClass: .object)
            transNode.nodeDescription = transition.description
            transNode.parentNodeId = sm.nodeId
            transNode.setTypeDefinition("i=2310") // TransitionType
            transNode.references.append(EditableReference(referenceType: "HasComponent", isForward: false,
                                                          targetNodeId: sm.nodeId))
            // Missing ends are validation errors; never write an empty target.
            let ends: [(String, String)] = [("FromState", transition.fromState), ("ToState", transition.toState),
                                            ("HasCause", transition.hasCause), ("HasEffect", transition.hasEffect)]
            for (referenceType, target) in ends where !target.isEmpty {
                transNode.references.append(EditableReference(referenceType: referenceType, isForward: true,
                                                              targetNodeId: target))
            }
            nodes.append(transNode)
            nodes.append(numberProperty("TransitionNumber", of: transition.nodeId, value: transition.transitionNumber))
        }
        return nodes
    }

    private func lower(_ program: EditableProgram) -> [EditableNode] {
        // Programs derive from ProgramStateMachineType; function blocks and
        // functions have no standard type without PLCopen and are exported
        // as plain ObjectTypes.
        let isProgram = program.programType == .program
        let node = typeNode(program.nodeId, name: program.name, description: program.description,
                            isAbstract: false, supertype: isProgram ? "i=2391" : "i=58")
        var nodes = [node]
        for (variables, writable) in [(program.inputVariables, true), (program.outputVariables, false)] {
            for variable in variables {
                let child = standardChild(
                    EditableNode(nodeId: childNodeId(variable.nodeId, owner: program.nodeId, name: variable.name),
                                 browseName: modelBrowseName(variable.name), displayName: variable.name,
                                 nodeClass: .variable),
                    of: program.nodeId, referenceType: "HasComponent")
                child.dataType = variable.dataType
                child.valueRank = variable.valueRank
                child.value = variable.initialValue
                child.nodeDescription = variable.description
                child.accessLevel = writable ? 3 : 1
                child.userAccessLevel = child.accessLevel
                child.setTypeDefinition("i=63") // BaseDataVariableType
                child.modellingRule = .mandatory
                nodes.append(child)
            }
        }
        if isProgram {
            // Mandatory overrides of the optional ProgramStateMachineType methods.
            let controls: [(Bool, String, String)] = [
                (program.hasStartMethod, "Start", "i=2426"), (program.hasSuspendMethod, "Suspend", "i=2427"),
                (program.hasResumeMethod, "Resume", "i=2428"), (program.hasStopMethod, "Halt", "i=2429"),
                (program.hasResetMethod, "Reset", "i=2430")
            ]
            for (enabled, methodName, declaration) in controls where enabled {
                let method = standardChild(
                    EditableNode(nodeId: NodeSetExporter.derivedNodeId(for: program.nodeId, suffix: methodName),
                                 browseName: methodName, displayName: methodName, nodeClass: .method),
                    of: program.nodeId, referenceType: "HasComponent")
                method.methodDeclarationId = declaration
                nodes.append(method)
            }
        }
        return nodes
    }

    private func lower(_ interface: EditableInterface) -> [EditableNode] {
        let supertype = interface.baseInterfaces.first { !$0.isEmpty } ?? "i=17602" // BaseInterfaceType
        let node = typeNode(interface.nodeId, name: interface.name, description: interface.description,
                            isAbstract: interface.isAbstract, supertype: supertype)
        var nodes = [node]
        for property in interface.properties {
            let child = standardChild(
                EditableNode(nodeId: childNodeId(property.nodeId, owner: interface.nodeId, name: property.name),
                             browseName: modelBrowseName(property.name), displayName: property.name,
                             nodeClass: .variable),
                of: interface.nodeId, referenceType: "HasProperty")
            child.dataType = property.dataType
            child.valueRank = property.valueRank
            child.accessLevel = property.accessLevel
            child.userAccessLevel = property.accessLevel
            child.setTypeDefinition("i=68") // PropertyType
            child.modellingRule = property.modellingRule.nodeSetRule
            nodes.append(child)
        }
        for member in interface.methods {
            let method = standardChild(
                EditableNode(nodeId: childNodeId(member.nodeId, owner: interface.nodeId, name: member.name),
                             browseName: modelBrowseName(member.name), displayName: member.name, nodeClass: .method),
                of: interface.nodeId, referenceType: "HasComponent")
            method.nodeDescription = member.description
            method.modellingRule = member.modellingRule.nodeSetRule
            method.inputArguments = member.inputArguments.map(Self.argument)
            method.outputArguments = member.outputArguments.map(Self.argument)
            nodes.append(method)
        }
        return nodes
    }

    // Building blocks

    private func typeNode(_ nodeId: String, name: String, description: String, isAbstract: Bool,
                          supertype: String) -> EditableNode {
        let node = EditableNode(nodeId: nodeId, browseName: modelBrowseName(name), displayName: name,
                                nodeClass: .objectType)
        node.nodeDescription = description
        node.isAbstract = isAbstract
        node.references.append(EditableReference(referenceType: "HasSubtype", isForward: false, targetNodeId: supertype))
        return node
    }

    /// NodeId of a member: its own one, else derived from the owner and name.
    func childNodeId(_ nodeId: String, owner: String, name: String) -> String {
        nodeId.isEmpty ? NodeSetExporter.derivedNodeId(for: owner, suffix: name) : nodeId
    }

    /// `child` placed under `owner` (inverse hierarchical reference, ParentNodeId).
    private func standardChild(_ child: EditableNode, of owner: String, referenceType: String) -> EditableNode {
        child.parentNodeId = owner
        child.references.append(EditableReference(referenceType: referenceType, isForward: false, targetNodeId: owner))
        if child.nodeClass == .method || child.nodeClass == .object || child.nodeClass == .variable {
            child.modellingRule = .mandatory
        }
        return child
    }

    private func lowerProperty(_ property: EditableEventProperty, of owner: String) -> EditableNode {
        let child = standardChild(
            EditableNode(nodeId: childNodeId(property.nodeId, owner: owner, name: property.name),
                         browseName: modelBrowseName(property.name), displayName: property.name, nodeClass: .variable),
            of: owner, referenceType: "HasProperty")
        child.dataType = property.dataType
        child.valueRank = property.valueRank
        child.nodeDescription = property.description
        child.setTypeDefinition("i=68") // PropertyType
        child.modellingRule = property.modellingRule.nodeSetRule
        return child
    }

    /// Override of a standard (ns=0) property with a default value.
    private func standardProperty(_ browseName: String, of owner: String, dataType: String, value: String) -> EditableNode {
        let child = standardChild(
            EditableNode(nodeId: NodeSetExporter.derivedNodeId(for: owner, suffix: browseName),
                         browseName: browseName, displayName: browseName, nodeClass: .variable),
            of: owner, referenceType: "HasProperty")
        child.dataType = dataType
        child.value = value
        child.setTypeDefinition("i=68")
        return child
    }

    /// StateNumber / TransitionNumber of a state or transition (instance, no rule).
    private func numberProperty(_ browseName: String, of owner: String, value: UInt32) -> EditableNode {
        let child = standardProperty(browseName, of: owner, dataType: "UInt32", value: String(value))
        child.modellingRule = nil
        return child
    }

    /// Mandatory override of an optional TwoStateVariable (ConfirmedState, …) with its Id.
    private func twoStateVariable(_ browseName: String, of owner: String) -> [EditableNode] {
        let variable = standardChild(
            EditableNode(nodeId: NodeSetExporter.derivedNodeId(for: owner, suffix: browseName),
                         browseName: browseName, displayName: browseName, nodeClass: .variable),
            of: owner, referenceType: "HasComponent")
        variable.dataType = "LocalizedText"
        variable.setTypeDefinition("i=8995") // TwoStateVariableType
        let id = standardProperty("Id", of: variable.nodeId, dataType: "Boolean", value: "")
        return [variable, id]
    }

    private static func argument(_ argument: EditableMethodArgument) -> EditableArgument {
        EditableArgument(name: argument.name, dataType: argument.dataType, valueRank: argument.valueRank,
                         description: argument.description)
    }

    // Model checks

    /// Problems of the modeled elements that the NodeSet validator cannot
    /// see (it only sees the lowered nodes).
    func modelIssues() -> [NodeSetValidator.Issue] {
        typealias Issue = NodeSetValidator.Issue
        var issues: [Issue] = []
        func check(name: String, nodeId: String, kind: String) {
            if name.trimmingCharacters(in: .whitespaces).isEmpty {
                issues.append(Issue(nodeId: nodeId, field: "Name",
                                    message: String(localized: "\(kind) \(nodeId) has an empty name."), severity: .error))
            }
            if nodeId.isEmpty {
                issues.append(Issue(nodeId: nil, field: "NodeId",
                                    message: String(localized: "\(kind) '\(name)' has an empty NodeId."), severity: .error))
            }
        }
        for structure in structures {
            check(name: structure.name, nodeId: structure.nodeId, kind: String(localized: "Structure"))
            if structure.fields.isEmpty && !structure.isUnion {
                issues.append(Issue(nodeId: structure.nodeId, field: "Fields",
                                    message: String(localized: "Structure '\(structure.name)' has no fields"), severity: .warning))
            }
            let names = structure.fields.map(\.name)
            if Set(names).count != names.count {
                issues.append(Issue(nodeId: structure.nodeId, field: "Fields",
                                    message: String(localized: "Structure '\(structure.name)' has fields with the same name."),
                                    severity: .error))
            }
        }
        for enumType in enumerations + optionSets {
            check(name: enumType.name, nodeId: enumType.nodeId, kind: String(localized: "Enumeration"))
            if enumType.isOptionSet,
               let bit = enumType.values.first(where: { $0.value < 0 || $0.value >= Int64(enumType.optionSetBaseType.bitWidth) }) {
                issues.append(Issue(nodeId: enumType.nodeId, field: "Values",
                                    message: String(localized: "Bit \(bit.value) of '\(bit.name)' does not fit into \(enumType.optionSetBaseType.rawValue)."),
                                    severity: .error))
            }
            if enumType.values.isEmpty {
                issues.append(Issue(nodeId: enumType.nodeId, field: "Values",
                                    message: String(localized: "Enumeration '\(enumType.name)' has no values"), severity: .warning))
            }
        }
        for event in eventTypes {
            check(name: event.name, nodeId: event.nodeId, kind: String(localized: "Event type"))
            if eventSupertype(event) == nil {
                issues.append(Issue(nodeId: event.nodeId, field: "BaseEventType",
                                    message: String(localized: "The base event type '\(event.baseEventType)' of '\(event.name)' is unknown; BaseEventType is used."),
                                    severity: .warning))
            }
        }
        for alarm in alarmTypes {
            check(name: alarm.name, nodeId: alarm.nodeId, kind: String(localized: "Alarm type"))
            if let high = alarm.highLimit, let highHigh = alarm.highHighLimit, high > highHigh {
                issues.append(Issue(nodeId: alarm.nodeId, field: "Limits",
                                    message: String(localized: "High limit of '\(alarm.name)' is above its HighHigh limit."), severity: .warning))
            }
        }
        for sm in stateMachines {
            check(name: sm.name, nodeId: sm.nodeId, kind: String(localized: "State machine"))
            if sm.states.isEmpty {
                issues.append(Issue(nodeId: sm.nodeId, field: "States",
                                    message: String(localized: "State machine '\(sm.name)' has no states"), severity: .error))
            } else if sm.effectiveInitialState == nil {
                issues.append(Issue(nodeId: sm.nodeId, field: "InitialState",
                                    message: String(localized: "State machine '\(sm.name)' has no initial state"), severity: .warning))
            }
            if sm.states.filter(\.isInitial).count > 1 {
                issues.append(Issue(nodeId: sm.nodeId, field: "InitialState",
                                    message: String(localized: "State machine '\(sm.name)' has more than one initial state."), severity: .error))
            }
            let stateIds = Set(sm.states.map(\.nodeId))
            for state in sm.states where state.nodeId.isEmpty {
                issues.append(Issue(nodeId: sm.nodeId, field: "States",
                                    message: String(localized: "State '\(state.name)' has no NodeId."), severity: .error))
            }
            for transition in sm.transitions {
                if transition.nodeId.isEmpty {
                    issues.append(Issue(nodeId: sm.nodeId, field: "Transitions",
                                        message: String(localized: "Transition '\(transition.name)' has no NodeId."), severity: .error))
                }
                if transition.fromState.isEmpty || transition.toState.isEmpty {
                    issues.append(Issue(nodeId: sm.nodeId, field: "Transitions",
                                        message: String(localized: "Transition '\(transition.name)' needs a From and a To state."),
                                        severity: .error))
                } else if !stateIds.contains(transition.fromState) || !stateIds.contains(transition.toState) {
                    issues.append(Issue(nodeId: sm.nodeId, field: "Transitions",
                                        message: String(localized: "Transition '\(transition.name)' refers to a state that does not exist."),
                                        severity: .error))
                }
            }
        }
        for program in programs {
            check(name: program.name, nodeId: program.nodeId, kind: String(localized: "Program"))
            if program.programType != .program {
                issues.append(Issue(nodeId: program.nodeId, field: "ProgramType",
                                    message: String(localized: "'\(program.name)' is exported as a plain ObjectType: function blocks and functions have no standard type without the PLCopen model."),
                                    severity: .info))
            } else if !program.hasStartMethod && !program.hasStopMethod {
                issues.append(Issue(nodeId: program.nodeId, field: "Methods",
                                    message: String(localized: "Program '\(program.name)' has no control methods"), severity: .info))
            }
            if !program.inOutVariables.isEmpty || !program.localVariables.isEmpty {
                issues.append(Issue(nodeId: program.nodeId, field: "Variables",
                                    message: String(localized: "In-out and local variables of '\(program.name)' are not exported (no standard mapping)."),
                                    severity: .info))
            }
        }
        for interface in interfaces {
            check(name: interface.name, nodeId: interface.nodeId, kind: String(localized: "Interface"))
            if interface.baseInterfaces.filter({ !$0.isEmpty }).count > 1 {
                issues.append(Issue(nodeId: interface.nodeId, field: "BaseInterfaces",
                                    message: String(localized: "Only the first base interface of '\(interface.name)' is exported (as its supertype)."),
                                    severity: .warning))
            }
        }
        return issues
    }
}
