//
//  ProfessionalEditorTypeEditors.swift
//  OPC_player
//
//  Type editor views for the Professional NodeSet Editor
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct ObjectTypeEditor: View {
    @Bindable var objectType: EditableNode
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            EditorHeader(title: "Object Type", icon: "cube.transparent", color: .purple)

            // Basic Properties
            GroupBox("Basic Properties") {
                VStack(alignment: .leading, spacing: 12) {
                    NodeBasicFields(node: objectType, viewModel: viewModel)

                    LabeledField(label: "Is Abstract") {
                        Toggle("Is Abstract", isOn: $objectType.isAbstract)
                            .labelsHidden()
                    }
                }
            }

            // Supertype = the inverse HasSubtype reference the export writes.
            GroupBox("Inheritance") {
                VStack(alignment: .leading, spacing: 12) {
                    LabeledField(label: "Parent Type") {
                        TypeReferencePicker(
                            title: "Parent Type",
                            selection: objectType.supertypeId(aliases: viewModel.currentProject?.aliasMap ?? [:]),
                            standard: [("i=58", "BaseObjectType"), ("i=61", "FolderType")],
                            // Itself would be a cycle.
                            custom: viewModel.objectTypeChoices.filter { $0.nodeId != objectType.nodeId },
                            resolve: viewModel.resolvedLabel(forNodeId:),
                            set: { viewModel.setSupertype(of: objectType, to: $0) })
                    }
                }
            }

            // Components & Properties
            GroupBox("Components") {
                ComponentsEditor(node: objectType, viewModel: viewModel)
            }

            Button {
                viewModel.instantiate(objectType)
            } label: {
                Label("Create Instance", systemImage: "cube.fill")
            }
            .help("Create an object of this type with copies of its mandatory components")

            // References
            GroupBox("References") {
                ReferencesEditor(node: objectType, viewModel: viewModel)
            }
        }
    }
}

struct VariableTypeEditor: View {
    @Bindable var variableType: EditableNode
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            EditorHeader(title: "Variable Type", icon: EditableNodeClass.variableType.iconName, color: EditableNodeClass.variableType.color)

            GroupBox("Basic Properties") {
                VStack(alignment: .leading, spacing: 12) {
                    NodeBasicFields(node: variableType, viewModel: viewModel, showsDescription: false)

                    LabeledField(label: "Is Abstract") {
                        Toggle("Is Abstract", isOn: $variableType.isAbstract)
                            .labelsHidden()
                    }
                }
            }

            GroupBox("Inheritance") {
                LabeledField(label: "Parent Type") {
                    TypeReferencePicker(
                        title: "Parent Type",
                        selection: variableType.supertypeId(aliases: viewModel.currentProject?.aliasMap ?? [:]),
                        standard: [("i=62", "BaseVariableType"), ("i=63", "BaseDataVariableType"),
                                   ("i=68", "PropertyType")],
                        custom: (viewModel.currentProject?.variableTypes ?? [])
                            .filter { $0.id != variableType.id }
                            .map { ($0.nodeId, $0.displayName.isEmpty ? $0.browseName : $0.displayName) },
                        resolve: viewModel.resolvedLabel(forNodeId:),
                        set: { viewModel.setSupertype(of: variableType, to: $0) })
                }
            }

            GroupBox("Data Type") {
                VStack(alignment: .leading, spacing: 12) {
                    LabeledField(label: "Data Type") {
                        DataTypeSelector(selection: $variableType.dataType, custom: viewModel.dataTypeChoices)
                    }

                    LabeledField(label: "Value Rank") {
                        Picker("Value Rank", selection: $variableType.valueRank) {
                            Text("Scalar (-1)").tag(-1)
                            Text("Any (-2)").tag(-2)
                            Text("ScalarOrOneDimension (-3)").tag(-3)
                            Text("One Dimension (1)").tag(1)
                            Text("Two Dimensions (2)").tag(2)
                        }
                        .labelsHidden()
                    }
                }
            }

            GroupBox("Components") {
                ComponentsEditor(node: variableType, viewModel: viewModel)
            }
        }
    }
}

/// Dedicated editor for ReferenceType nodes: they need Symmetric,
/// InverseName and a supertype, which the DataType editor does not offer.
struct ReferenceTypeEditor: View {
    @Bindable var referenceType: EditableNode
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            EditorHeader(title: "Reference Type", icon: EditableNodeClass.referenceType.iconName, color: EditableNodeClass.referenceType.color)

            GroupBox("Basic Properties") {
                VStack(alignment: .leading, spacing: 12) {
                    NodeBasicFields(node: referenceType, viewModel: viewModel)

                    LabeledField(label: "Is Abstract") {
                        Toggle("Is Abstract", isOn: $referenceType.isAbstract)
                            .labelsHidden()
                    }
                }
            }

            GroupBox("Reference Semantics") {
                VStack(alignment: .leading, spacing: 12) {
                    LabeledField(label: "Symmetric") {
                        Toggle("Symmetric", isOn: $referenceType.symmetric)
                            .labelsHidden()
                    }

                    LabeledField(label: "Inverse Name") {
                        VStack(alignment: .leading, spacing: 4) {
                            TextField("Inverse Name", text: $referenceType.inverseName)
                                .textFieldStyle(.roundedBorder)
                                // Symmetric references have no InverseName (UA Part 3).
                                .disabled(referenceType.symmetric)
                            if referenceType.symmetric {
                                Text("Symmetric references do not use an inverse name.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            GroupBox("Inheritance") {
                LabeledField(label: "Parent Type") {
                    TypeReferencePicker(
                        title: "Parent Type",
                        selection: referenceType.supertypeId(aliases: viewModel.currentProject?.aliasMap ?? [:]),
                        standard: [("i=31", "References"), ("i=33", "HierarchicalReferences"),
                                   ("i=32", "NonHierarchicalReferences"), ("i=34", "HasChild"),
                                   ("i=44", "Aggregates"), ("i=47", "HasComponent"), ("i=46", "HasProperty"),
                                   ("i=35", "Organizes")],
                        custom: viewModel.referenceTypeChoices.filter { $0.nodeId != referenceType.nodeId },
                        resolve: viewModel.resolvedLabel(forNodeId:),
                        set: { viewModel.setSupertype(of: referenceType, to: $0) })
                }
            }

            GroupBox("References") {
                ReferencesEditor(node: referenceType, viewModel: viewModel)
            }
        }
    }
}

/// DataType nodes of imported files: also their structure fields or enum
/// values are editable (the imported definition XML is used until they change).
struct DataTypeEditor: View {
    @Bindable var dataType: EditableNode
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            EditorHeader(title: "Data Type", icon: "doc.text", color: .cyan)

            GroupBox("Basic Properties") {
                VStack(alignment: .leading, spacing: 12) {
                    NodeBasicFields(node: dataType, viewModel: viewModel)

                    LabeledField(label: "Is Abstract") {
                        Toggle("Is Abstract", isOn: $dataType.isAbstract)
                            .labelsHidden()
                    }
                }
            }

            GroupBox("Inheritance") {
                LabeledField(label: "Parent Type") {
                    TypeReferencePicker(
                        title: "Parent Type",
                        selection: dataType.supertypeId(aliases: viewModel.currentProject?.aliasMap ?? [:]),
                        standard: [("i=24", "BaseDataType"), ("i=22", "Structure"), ("i=12756", "Union"),
                                   ("i=29", "Enumeration")],
                        custom: viewModel.dataTypeChoices.filter { $0.nodeId != dataType.nodeId },
                        resolve: viewModel.resolvedLabel(forNodeId:),
                        set: { viewModel.setSupertype(of: dataType, to: $0) })
                }
            }

            if !dataType.enumValues.isEmpty {
                GroupBox(dataType.isOptionSet ? "Option Set Bits (\(dataType.enumValues.count))" : "Enumeration Values (\(dataType.enumValues.count))") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach($dataType.enumValues) { $entry in
                            HStack(spacing: 8) {
                                TextField("Name", text: $entry.name)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 160)
                                TextField(dataType.isOptionSet ? "Bit" : "Value", value: $entry.value, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 80)
                                Spacer()
                                Button(role: .destructive) {
                                    dataType.enumValues.removeAll { $0.id == entry.id }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .help("Delete value")
                                .accessibilityLabel(Text("Delete value"))
                            }
                        }
                        Button {
                            let next = (dataType.enumValues.map(\.value).max() ?? -1) + 1
                            dataType.enumValues.append(EnumValueEntry(name: "Value\(next)", value: next))
                        } label: {
                            Label("Add Value", systemImage: "plus.circle")
                        }
                    }
                }
            } else {
                GroupBox(dataType.isUnion ? "Union Fields (\(dataType.structureFields.count))" : "Structure Fields (\(dataType.structureFields.count))") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach($dataType.structureFields) { $field in
                            HStack(spacing: 8) {
                                TextField("Name", text: $field.name)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 140)
                                DataTypeSelector(selection: $field.dataType, custom: viewModel.dataTypeChoices)
                                    .frame(minWidth: 140)
                                Toggle("Optional", isOn: $field.isOptional)
                                    .disabled(dataType.isUnion)
                                Button(role: .destructive) {
                                    dataType.structureFields.removeAll { $0.id == field.id }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .help("Delete field")
                                .accessibilityLabel(Text("Delete field"))
                            }
                        }
                        HStack {
                            Button {
                                dataType.structureFields.append(
                                    StructureField(name: "Field\(dataType.structureFields.count + 1)", dataType: "String"))
                            } label: {
                                Label("Add Field", systemImage: "plus.circle")
                            }
                            Toggle("Is Union", isOn: $dataType.isUnion)
                        }
                    }
                }
            }
        }
    }
}
