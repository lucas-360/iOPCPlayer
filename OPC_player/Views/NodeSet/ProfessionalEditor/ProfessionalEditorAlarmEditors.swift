//
//  ProfessionalEditorAlarmEditors.swift
//  OPC_player
//
//  Alarm editor views for the Professional NodeSet Editor
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct AlarmTypeEditor: View {
    @Bindable var alarmType: EditableAlarmType
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            EditorHeader(title: "Alarm Type", icon: "exclamationmark.triangle", color: .red)

            GroupBox("Basic Properties") {
                VStack(alignment: .leading, spacing: 12) {
                    // The name is the exported BrowseName and DisplayName.
                    LabeledField(label: "Name") {
                        TextField("Name", text: $alarmType.name)
                            .textFieldStyle(.roundedBorder)
                    }

                    LabeledField(label: "Node ID") {
                        NodeIdField(nodeId: alarmType.nodeId) {
                            viewModel.renameNodeId(from: alarmType.nodeId, to: $0)
                        }
                    }

                    LabeledField(label: "Description") {
                        TextField("Description", text: $alarmType.description, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(2...4)
                    }

                    LabeledField(label: "Base Alarm Type") {
                        Picker("Base Alarm Type", selection: $alarmType.baseAlarmType) {
                            ForEach(EditableAlarmType.AlarmBaseType.allCases, id: \.self) { type in
                                Text(type.rawValue).tag(type)
                            }
                        }
                        .labelsHidden()
                    }

                    LabeledField(label: "Severity") {
                        Slider(value: Binding(
                            get: { Double(alarmType.severity) },
                            set: { alarmType.severity = UInt16($0) }
                        ), in: 0...1000, step: 100) {
                            Text("Severity")
                        }
                        .labelsHidden()
                        .accessibilityValue(Text(verbatim: "\(alarmType.severity)"))

                        // The slider alone does not show the exact severity.
                        Text(verbatim: "\(alarmType.severity)")
                            .font(.caption.monospacedDigit())
                            .accessibilityHidden(true)
                    }

                    LabeledField(label: "Is Abstract") {
                        Toggle("Is Abstract", isOn: $alarmType.isAbstract)
                            .labelsHidden()
                    }
                }
            }

            GroupBox("Alarm Settings") {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("Confirm Required", isOn: $alarmType.confirmRequired)
                        .help("Exported as mandatory ConfirmedState and Confirm method")
                    Toggle("Suppression Enabled", isOn: $alarmType.suppressionEnabled)
                        .help("Exported as mandatory SuppressedState")
                    Toggle("Shelving Enabled", isOn: $alarmType.shelvingEnabled)
                        .help("Exported as mandatory ShelvingState")
                    Text("Acknowledging is always part of an alarm (AckedState and Acknowledge are mandatory in AcknowledgeableConditionType).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if alarmType.baseAlarmType.hasLimits {
                GroupBox("Limit Settings") {
                    VStack(alignment: .leading, spacing: 12) {
                        OptionalDoubleField(label: "High High Limit", value: $alarmType.highHighLimit)
                        OptionalDoubleField(label: "High Limit", value: $alarmType.highLimit)
                        OptionalDoubleField(label: "Low Limit", value: $alarmType.lowLimit)
                        OptionalDoubleField(label: "Low Low Limit", value: $alarmType.lowLowLimit)
                        Text("Set limits are exported as mandatory limit properties with this default value.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            GroupBox("Alarm Properties (\(alarmType.properties.count))") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(alarmType.properties) { prop in
                        EventPropertyRow(property: prop, dataTypes: viewModel.dataTypeChoices) {
                            viewModel.removeProperty(prop, alarm: alarmType)
                        }
                    }

                    Button {
                        viewModel.addProperty(alarm: alarmType)
                    } label: {
                        Label("Add Property", systemImage: "plus.circle")
                    }
                }
            }
        }
    }
}

struct OptionalDoubleField: View {
    let label: LocalizedStringKey
    @Binding var value: Double?

    var body: some View {
        HStack {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 120, alignment: .leading)

            if let val = value {
                TextField(label, value: Binding(
                    get: { val },
                    set: { value = $0 }
                ), format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: 100)

                Button {
                    value = nil
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.borderless)
                .help("Clear value")
                .accessibilityLabel(Text("Clear value"))
            } else {
                Button("Set") {
                    value = 0
                }
            }
        }
    }
}
