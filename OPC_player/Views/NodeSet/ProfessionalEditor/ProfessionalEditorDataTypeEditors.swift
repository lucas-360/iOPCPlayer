//
//  ProfessionalEditorDataTypeEditors.swift
//  OPC_player
//
//  Data type editor views for the Professional NodeSet Editor
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct StructureEditor: View {
    @Bindable var structure: EditableStructuredDataType
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            EditorHeader(title: "Structure", icon: "rectangle.3.group", color: .cyan)

            GroupBox("Basic Properties") {
                VStack(alignment: .leading, spacing: 12) {
                    LabeledField(label: "Name") {
                        TextField("Name", text: $structure.name)
                            .textFieldStyle(.roundedBorder)
                    }

                    LabeledField(label: "Node ID") {
                        NodeIdField(nodeId: structure.nodeId) {
                            viewModel.renameNodeId(from: structure.nodeId, to: $0)
                        }
                    }

                    LabeledField(label: "Description") {
                        TextField("Description", text: $structure.description, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(2...4)
                    }

                    LabeledField(label: "Is Abstract") {
                        Toggle("Is Abstract", isOn: $structure.isAbstract)
                            .labelsHidden()
                    }

                    LabeledField(label: "Is Union") {
                        Toggle("Is Union", isOn: $structure.isUnion)
                            .labelsHidden()
                            .help("A union holds exactly one of its fields (exported as subtype of Union)")
                    }

                    if !structure.isUnion {
                        LabeledField(label: "Base Type") {
                            let others = (viewModel.currentProject?.structures ?? []).filter { $0.id != structure.id }
                            TypeReferencePicker(
                                title: "Base Type",
                                selection: structure.baseType,
                                standard: [("Structure", "Structure")],
                                custom: others.map { ($0.nodeId, $0.name) },
                                resolve: viewModel.resolvedLabel(forNodeId:),
                                set: { structure.baseType = $0 })
                        }
                    }
                }
            }

            GroupBox("Fields (\(structure.fields.count))") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(structure.fields) { field in
                        StructureFieldRow(field: field, structure: structure, dataTypes: viewModel.dataTypeChoices)
                    }

                    Button {
                        structure.addField(EditableStructureField(name: "Field\(structure.fields.count + 1)"))
                    } label: {
                        Label("Add Field", systemImage: "plus.circle")
                    }
                }
            }
        }
    }
}

struct StructureFieldRow: View {
    @Bindable var field: EditableStructureField
    var structure: EditableStructuredDataType
    var dataTypes: [(nodeId: String, label: String)] = []

    var body: some View {
        HStack(spacing: 8) {
            TextField("Name", text: $field.name)
                .textFieldStyle(.roundedBorder)
                .frame(width: 150)

            DataTypeSelector(selection: $field.dataType, custom: dataTypes)
                .frame(minWidth: 150)

            // Union fields are alternatives; IsOptional has no meaning there.
            Toggle("Optional", isOn: $field.isOptional)
                .disabled(structure.isUnion)

            Button(role: .destructive) {
                structure.removeField(field)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete field")
            .accessibilityLabel(Text("Delete field"))
        }
    }
}

struct EnumerationEditor: View {
    @Bindable var enumeration: EditableEnumeration
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            EditorHeader(
                title: enumeration.isOptionSet ? "Option Set" : "Enumeration",
                icon: enumeration.isOptionSet ? "checklist" : "list.number",
                color: enumeration.isOptionSet ? .orange : .yellow
            )

            GroupBox("Basic Properties") {
                VStack(alignment: .leading, spacing: 12) {
                    LabeledField(label: "Name") {
                        TextField("Name", text: $enumeration.name)
                            .textFieldStyle(.roundedBorder)
                    }

                    LabeledField(label: "Node ID") {
                        NodeIdField(nodeId: enumeration.nodeId) {
                            viewModel.renameNodeId(from: enumeration.nodeId, to: $0)
                        }
                    }

                    LabeledField(label: "Description") {
                        TextField("Description", text: $enumeration.description, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(2...4)
                    }

                    // Moves the element between Enumerations and Option Sets.
                    LabeledField(label: "Is Option Set") {
                        Toggle("Is Option Set", isOn: Binding(
                            get: { enumeration.isOptionSet },
                            set: { viewModel.setOptionSet(enumeration, $0) }
                        ))
                        .labelsHidden()
                    }

                    if enumeration.isOptionSet {
                        LabeledField(label: "Base Type") {
                            Picker("Base Type", selection: $enumeration.optionSetBaseType) {
                                ForEach(OptionSetBaseType.allCases) { type in
                                    Text(verbatim: type.rawValue).tag(type)
                                }
                            }
                            .labelsHidden()
                        }
                    }
                }
            }

            GroupBox("Values (\(enumeration.values.count))") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(enumeration.values) { value in
                        EnumValueRow(value: value, enumeration: enumeration)
                    }

                    Button {
                        guard let next = enumeration.generateNextValue() else { return }
                        let newValue = EditableEnumValue(
                            name: "Value\(enumeration.values.count)",
                            value: next
                        )
                        enumeration.addValue(newValue)
                    } label: {
                        Label("Add Value", systemImage: "plus.circle")
                    }
                    // All bits of the base type (or the Int32 range) are used.
                    .disabled(enumeration.generateNextValue() == nil)
                }
            }
        }
    }
}

struct EnumValueRow: View {
    @Bindable var value: EditableEnumValue
    var enumeration: EditableEnumeration

    var body: some View {
        HStack(spacing: 8) {
            TextField("Name", text: $value.name)
                .textFieldStyle(.roundedBorder)
                .frame(width: 150)

            TextField(enumeration.isOptionSet ? "Bit" : "Value", value: $value.value, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: 80)
                .help(enumeration.isOptionSet ? "Bit position (0 = lowest bit)" : "Enumeration value")

            if enumeration.isOptionSet {
                // Mask hint; only for valid bit positions (no overflow).
                if value.value >= 0 && value.value < Int64(enumeration.optionSetBaseType.bitWidth) {
                    Text(verbatim: "(0x\(String(UInt64(1) << UInt64(value.value), radix: 16, uppercase: true)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("invalid bit")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Spacer()

            Button(role: .destructive) {
                enumeration.removeValue(value)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete value")
            .accessibilityLabel(Text("Delete value"))
        }
    }
}
