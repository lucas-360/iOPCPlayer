//
//  ProfessionalEditorMethodEventEditors.swift
//  OPC_player
//
//  Method and event editor views for the Professional NodeSet Editor
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct MethodEditor: View {
    @Bindable var method: EditableNode
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            EditorHeader(title: "Method", icon: "function", color: .orange)

            GroupBox("Basic Properties") {
                VStack(alignment: .leading, spacing: 12) {
                    NodeBasicFields(node: method, viewModel: viewModel)

                    LabeledField(label: "Modeling Rule") {
                        ModellingRulePicker(node: method)
                    }
                }
            }

            GroupBox("Input Arguments (\(method.inputArguments.count))") {
                ArgumentsEditor(arguments: $method.inputArguments, argumentType: "Input",
                                addButtonTitle: "Add Input Argument", dataTypes: viewModel.dataTypeChoices)
            }

            GroupBox("Output Arguments (\(method.outputArguments.count))") {
                ArgumentsEditor(arguments: $method.outputArguments, argumentType: "Output",
                                addButtonTitle: "Add Output Argument", dataTypes: viewModel.dataTypeChoices)
            }

            GroupBox("References") {
                ReferencesEditor(node: method, viewModel: viewModel)
            }
        }
    }
}

struct ArgumentsEditor: View {
    @Binding var arguments: [EditableArgument]
    // Verbatim "Input"/"Output" — drives the generated argument name only.
    let argumentType: String
    // Localizable button label, kept separate from the name-generation logic.
    let addButtonTitle: LocalizedStringKey
    var dataTypes: [(nodeId: String, label: String)] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(arguments.enumerated()), id: \.element.id) { index, argument in
                ArgumentRow(argument: argument, arguments: $arguments, index: index, dataTypes: dataTypes)
            }

            Button {
                arguments.append(EditableArgument(name: "\(argumentType.lowercased())\(arguments.count + 1)"))
            } label: {
                Label(addButtonTitle, systemImage: "plus.circle")
            }
        }
    }
}

struct ArgumentRow: View {
    @Bindable var argument: EditableArgument
    @Binding var arguments: [EditableArgument]
    let index: Int
    var dataTypes: [(nodeId: String, label: String)] = []

    var body: some View {
        HStack(spacing: 8) {
            TextField("Name", text: $argument.name)
                .textFieldStyle(.roundedBorder)
                .frame(width: 120)

            DataTypeSelector(selection: $argument.dataType, custom: dataTypes)
                .frame(minWidth: 140)

            // Hidden title (VoiceOver keeps it); popup sizes to its content.
            Picker("Rank", selection: $argument.valueRank) {
                Text("Scalar").tag(-1)
                Text("Array").tag(1)
            }
            .labelsHidden()
            .fixedSize()

            TextField("Description", text: $argument.description)
                .textFieldStyle(.roundedBorder)

            Button(role: .destructive) {
                arguments.removeAll { $0.id == argument.id }
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete argument")
            .accessibilityLabel(Text("Delete argument"))
        }
    }
}

struct EventTypeEditor: View {
    @Bindable var eventType: EditableEventType
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            EditorHeader(title: "Event Type", icon: "bell", color: .blue)

            GroupBox("Basic Properties") {
                VStack(alignment: .leading, spacing: 12) {
                    // The name is the exported BrowseName and DisplayName.
                    LabeledField(label: "Name") {
                        TextField("Name", text: $eventType.name)
                            .textFieldStyle(.roundedBorder)
                    }

                    LabeledField(label: "Node ID") {
                        NodeIdField(nodeId: eventType.nodeId) {
                            viewModel.renameNodeId(from: eventType.nodeId, to: $0)
                        }
                    }

                    LabeledField(label: "Description") {
                        TextField("Description", text: $eventType.description, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(2...4)
                    }

                    LabeledField(label: "Base Event Type") {
                        let projectEvents = (viewModel.currentProject?.eventTypes ?? []).filter { $0.id != eventType.id }
                        TypeReferencePicker(
                            title: "Base Event Type",
                            selection: eventType.baseEventType,
                            standard: StandardEventTypes.all.map { ($0.name, $0.name) },
                            custom: projectEvents.map { ($0.nodeId, $0.name) },
                            resolve: viewModel.resolvedLabel(forNodeId:),
                            set: { eventType.baseEventType = $0 })
                    }

                    LabeledField(label: "Default Severity") {
                        Slider(value: Binding(
                            get: { Double(eventType.severity) },
                            set: { eventType.severity = UInt16($0) }
                        ), in: 0...1000, step: 100) {
                            Text("Default Severity")
                        }
                        .labelsHidden()
                        .accessibilityValue(Text(verbatim: "\(eventType.severity)"))

                        Text(verbatim: "\(eventType.severity)")
                            .font(.caption.monospacedDigit())
                            .accessibilityHidden(true)
                    }

                    LabeledField(label: "Is Abstract") {
                        Toggle("Is Abstract", isOn: $eventType.isAbstract)
                            .labelsHidden()
                    }
                }
            }

            GroupBox("Event Properties (\(eventType.properties.count))") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(eventType.properties) { prop in
                        EventPropertyRow(property: prop, dataTypes: viewModel.dataTypeChoices) {
                            viewModel.removeProperty(prop, event: eventType)
                        }
                    }

                    Button {
                        viewModel.addProperty(event: eventType)
                    } label: {
                        Label("Add Property", systemImage: "plus.circle")
                    }
                }
            }
        }
    }
}

struct EventPropertyRow: View {
    @Bindable var property: EditableEventProperty
    var dataTypes: [(nodeId: String, label: String)] = []
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            TextField("Name", text: $property.name)
                .textFieldStyle(.roundedBorder)
                .frame(width: 150)

            DataTypeSelector(selection: $property.dataType, custom: dataTypes)
                .frame(minWidth: 140)

            Picker("Modeling Rule", selection: $property.modellingRule) {
                ForEach(ModellingRule.allCases, id: \.self) { rule in
                    Text(rule.localizedLabel).tag(rule)
                }
            }
            .labelsHidden()
            .fixedSize()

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
