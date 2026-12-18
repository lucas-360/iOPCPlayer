//
//  ProfessionalEditorProgramInterfaceEditors.swift
//  OPC_player
//
//  Program and interface editor views for the Professional NodeSet Editor
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct ProgramEditor: View {
    @Bindable var program: EditableProgram
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            EditorHeader(title: "Program", icon: program.programType.iconName, color: .blue)

            GroupBox("Basic Properties") {
                VStack(alignment: .leading, spacing: 12) {
                    // The name is the exported BrowseName and DisplayName.
                    LabeledField(label: "Name") {
                        TextField("Name", text: $program.name)
                            .textFieldStyle(.roundedBorder)
                    }

                    LabeledField(label: "Node ID") {
                        NodeIdField(nodeId: program.nodeId) {
                            viewModel.renameNodeId(from: program.nodeId, to: $0)
                        }
                    }

                    LabeledField(label: "Program Type") {
                        VStack(alignment: .leading, spacing: 4) {
                            Picker("Program Type", selection: $program.programType) {
                                ForEach(EditableProgram.ProgramType.allCases, id: \.self) { type in
                                    Text(type.localizedLabel).tag(type)
                                }
                            }
                            .labelsHidden()
                            if program.programType != .program {
                                Text("Exported as a plain ObjectType (no standard type without the PLCopen model).")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    LabeledField(label: "Description") {
                        TextField("Description", text: $program.description, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(2...4)
                    }
                }
            }

            if program.programType == .program {
                // Mandatory overrides of the ProgramStateMachineType methods.
                GroupBox("Control Methods") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Start Method", isOn: $program.hasStartMethod)
                        Toggle("Halt Method", isOn: $program.hasStopMethod)
                        Toggle("Suspend Method", isOn: $program.hasSuspendMethod)
                        Toggle("Resume Method", isOn: $program.hasResumeMethod)
                        Toggle("Reset Method", isOn: $program.hasResetMethod)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            GroupBox("Input Variables (\(program.inputVariables.count))") {
                ProgramVariablesEditor(program: program, input: true, viewModel: viewModel)
            }

            GroupBox("Output Variables (\(program.outputVariables.count))") {
                ProgramVariablesEditor(program: program, input: false, viewModel: viewModel)
            }
        }
    }
}

struct ProgramVariablesEditor: View {
    var program: EditableProgram
    let input: Bool
    var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(input ? program.inputVariables : program.outputVariables) { variable in
                ProgramVariableRow(variable: variable, dataTypes: viewModel.dataTypeChoices) {
                    viewModel.removeVariable(variable, from: program)
                }
            }

            Button {
                viewModel.addVariable(to: program, input: input)
            } label: {
                Label("Add Variable", systemImage: "plus.circle")
            }
        }
    }
}

struct ProgramVariableRow: View {
    @Bindable var variable: EditableProgramVariable
    var dataTypes: [(nodeId: String, label: String)] = []
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            TextField("Name", text: $variable.name)
                .textFieldStyle(.roundedBorder)
                .frame(width: 120)

            DataTypeSelector(selection: $variable.dataType, custom: dataTypes)
                .frame(minWidth: 140)

            TextField("Initial", text: $variable.initialValue)
                .textFieldStyle(.roundedBorder)
                .frame(width: 80)

            Toggle("Retain", isOn: $variable.retain)
                .help("Documentation only: OPC UA has no standard attribute for it")

            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete variable")
            .accessibilityLabel(Text("Delete variable"))
        }
    }
}

struct InterfaceEditor: View {
    @Bindable var interface: EditableInterface
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            EditorHeader(title: "Interface", icon: "rectangle.connected.to.line.below", color: .pink)

            GroupBox("Basic Properties") {
                VStack(alignment: .leading, spacing: 12) {
                    // The name is the exported BrowseName and DisplayName.
                    LabeledField(label: "Name") {
                        TextField("Name", text: $interface.name)
                            .textFieldStyle(.roundedBorder)
                    }

                    LabeledField(label: "Node ID") {
                        NodeIdField(nodeId: interface.nodeId) {
                            viewModel.renameNodeId(from: interface.nodeId, to: $0)
                        }
                    }

                    LabeledField(label: "Description") {
                        TextField("Description", text: $interface.description, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(2...4)
                    }

                    LabeledField(label: "Base Interface") {
                        let others = (viewModel.currentProject?.interfaces ?? []).filter { $0.id != interface.id }
                        TypeReferencePicker(
                            title: "Base Interface",
                            selection: interface.baseInterfaces.first ?? "i=17602",
                            standard: [("i=17602", "BaseInterfaceType")],
                            // Project interfaces and interfaces of loaded specifications.
                            custom: others.map { ($0.nodeId, $0.name) }
                                + (viewModel.currentProject?.catalog ?? [])
                                    .filter { $0.nodeClass == .objectType && $0.supertypeId == "i=17602" }
                                    .map { ($0.nodeId, $0.displayName) },
                            resolve: viewModel.resolvedLabel(forNodeId:),
                            set: { newValue in
                                let rest = interface.baseInterfaces.dropFirst()
                                interface.baseInterfaces = newValue == "i=17602" && rest.isEmpty ? [] : [newValue] + rest
                            })
                    }

                    LabeledField(label: "Is Abstract") {
                        Toggle("Is Abstract", isOn: $interface.isAbstract)
                            .labelsHidden()
                    }
                }
            }

            GroupBox("Properties (\(interface.properties.count))") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(interface.properties) { prop in
                        InterfacePropertyRow(property: prop, dataTypes: viewModel.dataTypeChoices) {
                            viewModel.removeInterfaceProperty(prop, from: interface)
                        }
                    }

                    Button {
                        viewModel.addInterfaceProperty(to: interface)
                    } label: {
                        Label("Add Property", systemImage: "plus.circle")
                    }
                }
            }

            GroupBox("Methods (\(interface.methods.count))") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(interface.methods) { method in
                        InterfaceMethodRow(method: method, dataTypes: viewModel.dataTypeChoices) {
                            viewModel.removeInterfaceMethod(method, from: interface)
                        }
                    }

                    Button {
                        viewModel.addInterfaceMethod(to: interface)
                    } label: {
                        Label("Add Method", systemImage: "plus.circle")
                    }
                }
            }
        }
    }
}

struct InterfacePropertyRow: View {
    @Bindable var property: EditableInterfaceProperty
    var dataTypes: [(nodeId: String, label: String)] = []
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            TextField("Name", text: $property.name)
                .textFieldStyle(.roundedBorder)
                .frame(width: 150)

            DataTypeSelector(selection: $property.dataType, custom: dataTypes)
                .frame(minWidth: 140)

            // Hidden title (VoiceOver keeps it); popup sizes to its content.
            Picker("Modeling Rule", selection: $property.modellingRule) {
                ForEach(ModellingRule.allCases, id: \.self) { rule in
                    Text(rule.localizedLabel).tag(rule)
                }
            }
            .labelsHidden()
            .fixedSize()

            Toggle("Writable", isOn: Binding(
                get: { property.accessLevel & 0x02 != 0 },
                set: { property.accessLevel = $0 ? property.accessLevel | 0x02 : property.accessLevel & ~0x02 }
            ))

            Spacer()

            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete property")
            .accessibilityLabel(Text("Delete property"))
        }
    }
}

struct InterfaceMethodRow: View {
    @Bindable var method: EditableInterfaceMethod
    var dataTypes: [(nodeId: String, label: String)] = []
    let onDelete: () -> Void
    @State private var showArguments = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Name", text: $method.name)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 150)

                Picker("Modeling Rule", selection: $method.modellingRule) {
                    ForEach(ModellingRule.allCases, id: \.self) { rule in
                        Text(rule.localizedLabel).tag(rule)
                    }
                }
                .labelsHidden()
                .fixedSize()

                Button {
                    showArguments.toggle()
                } label: {
                    Text("Arguments: \(method.inputArguments.count) in, \(method.outputArguments.count) out")
                        .font(.caption)
                }
                .buttonStyle(.link)

                Spacer()

                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Delete method")
                .accessibilityLabel(Text("Delete method"))
            }

            if showArguments {
                MethodArgumentList(title: "Input Arguments", arguments: $method.inputArguments, prefix: "in",
                                   dataTypes: dataTypes)
                MethodArgumentList(title: "Output Arguments", arguments: $method.outputArguments, prefix: "out",
                                   dataTypes: dataTypes)
            }
        }
    }
}

/// Arguments of an interface method.
struct MethodArgumentList: View {
    let title: LocalizedStringKey
    @Binding var arguments: [EditableMethodArgument]
    let prefix: String
    var dataTypes: [(nodeId: String, label: String)] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(arguments) { argument in
                MethodArgumentRow(argument: argument, dataTypes: dataTypes) {
                    arguments.removeAll { $0.id == argument.id }
                }
            }
            Button {
                arguments.append(EditableMethodArgument(name: "\(prefix)\(arguments.count + 1)"))
            } label: {
                Label("Add Argument", systemImage: "plus.circle")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
        }
        .padding(.leading, 16)
    }
}

struct MethodArgumentRow: View {
    @Bindable var argument: EditableMethodArgument
    var dataTypes: [(nodeId: String, label: String)] = []
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            TextField("Name", text: $argument.name)
                .textFieldStyle(.roundedBorder)
                .frame(width: 120)
            DataTypeSelector(selection: $argument.dataType, custom: dataTypes)
                .frame(minWidth: 140)
            Picker("Rank", selection: $argument.valueRank) {
                Text("Scalar").tag(-1)
                Text("Array").tag(1)
            }
            .labelsHidden()
            .fixedSize()
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete argument")
            .accessibilityLabel(Text("Delete argument"))
        }
    }
}
