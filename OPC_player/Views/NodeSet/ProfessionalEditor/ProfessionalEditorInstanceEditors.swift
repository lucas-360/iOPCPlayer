//
//  ProfessionalEditorInstanceEditors.swift
//  OPC_player
//
//  Instance editor views for the Professional NodeSet Editor
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct ObjectEditor: View {
    @Bindable var object: EditableNode
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            EditorHeader(title: "Object", icon: EditableNodeClass.object.iconName, color: EditableNodeClass.object.color)

            GroupBox("Basic Properties") {
                VStack(alignment: .leading, spacing: 12) {
                    NodeBasicFields(node: object, viewModel: viewModel)
                }
            }

            GroupBox("Type Definition") {
                VStack(alignment: .leading, spacing: 12) {
                    // The HasTypeDefinition reference, not the parent.
                    LabeledField(label: "Type") {
                        TypeReferencePicker(
                            title: "Type",
                            selection: object.typeDefinitionId(aliases: viewModel.currentProject?.aliasMap ?? [:]),
                            standard: [("i=58", "BaseObjectType"), ("i=61", "FolderType")],
                            // Project-defined ObjectTypes so an instance can be
                            // typed against a type the user actually modeled.
                            custom: viewModel.objectTypeChoices,
                            resolve: viewModel.resolvedLabel(forNodeId:),
                            set: { viewModel.setTypeDefinition(of: object, to: $0) })
                    }

                    LabeledField(label: "Modeling Rule") {
                        ModellingRulePicker(node: object)
                    }
                }
            }

            GroupBox("Components") {
                ComponentsEditor(node: object, viewModel: viewModel)
            }

            GroupBox("References") {
                ReferencesEditor(node: object, viewModel: viewModel)
            }
        }
    }
}

struct VariableEditor: View {
    @Bindable var variable: EditableNode
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            EditorHeader(title: "Variable", icon: EditableNodeClass.variable.iconName, color: EditableNodeClass.variable.color)

            GroupBox("Basic Properties") {
                VStack(alignment: .leading, spacing: 12) {
                    NodeBasicFields(node: variable, viewModel: viewModel, showsDescription: false)
                }
            }

            GroupBox("Data Type") {
                VStack(alignment: .leading, spacing: 12) {
                    LabeledField(label: "Data Type") {
                        DataTypeSelector(selection: $variable.dataType, custom: viewModel.dataTypeChoices)
                    }

                    LabeledField(label: "Value Rank") {
                        Picker("Value Rank", selection: $variable.valueRank) {
                            Text("Scalar").tag(-1)
                            Text("Any (-2)").tag(-2)
                            Text("ScalarOrOneDimension (-3)").tag(-3)
                            Text("Array").tag(1)
                            Text("TwoDimensions (2)").tag(2)
                        }
                        .labelsHidden()
                    }

                    LabeledField(label: "Initial Value") {
                        TextField("Value", text: $variable.value)
                            .textFieldStyle(.roundedBorder)
                    }
                }
            }

            GroupBox("Type Definition") {
                LabeledField(label: "Type") {
                    TypeReferencePicker(
                        title: "Type",
                        selection: variable.typeDefinitionId(aliases: viewModel.currentProject?.aliasMap ?? [:]),
                        standard: [("i=63", "BaseDataVariableType"), ("i=68", "PropertyType")],
                        custom: (viewModel.currentProject?.variableTypes ?? [])
                            .map { ($0.nodeId, $0.displayName.isEmpty ? $0.browseName : $0.displayName) },
                        resolve: viewModel.resolvedLabel(forNodeId:),
                        set: { viewModel.setTypeDefinition(of: variable, to: $0) })
                }
            }

            GroupBox("Modeling Rule") {
                ModellingRulePicker(node: variable)
            }

            // UserAccessLevel follows the toggles (see EditableNode.setAccessBit).
            GroupBox("Access Level") {
                VStack(alignment: .leading, spacing: 8) {
                    NodeAccessBitToggle(node: variable, label: "Read", bit: 0x01)
                    NodeAccessBitToggle(node: variable, label: "Write", bit: 0x02)
                    NodeAccessBitToggle(node: variable, label: "History Read", bit: 0x04)
                    NodeAccessBitToggle(node: variable, label: "History Write", bit: 0x08)
                }
            }

            GroupBox("References") {
                ReferencesEditor(node: variable, viewModel: viewModel)
            }
        }
    }
}

/// AccessLevel bit of a variable; UserAccessLevel is kept consistent.
struct NodeAccessBitToggle: View {
    @Bindable var node: EditableNode
    let label: LocalizedStringKey
    let bit: UInt8

    var body: some View {
        Toggle(label, isOn: Binding(
            get: { node.accessLevel & bit != 0 },
            set: { node.setAccessBit(bit, $0) }
        ))
    }
}
