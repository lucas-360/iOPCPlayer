//
//  ProfessionalEditorStateMachineEditors.swift
//  OPC_player
//
//  State machine editor views for the Professional NodeSet Editor
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct StateMachineEditor: View {
    @Bindable var stateMachine: EditableStateMachine
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            EditorHeader(title: "State Machine", icon: "arrow.triangle.swap", color: .green)

            GroupBox("Basic Properties") {
                VStack(alignment: .leading, spacing: 12) {
                    // The name is the exported BrowseName and DisplayName.
                    LabeledField(label: "Name") {
                        TextField("Name", text: $stateMachine.name)
                            .textFieldStyle(.roundedBorder)
                    }

                    LabeledField(label: "Node ID") {
                        NodeIdField(nodeId: stateMachine.nodeId) {
                            viewModel.renameNodeId(from: stateMachine.nodeId, to: $0)
                        }
                    }

                    LabeledField(label: "Description") {
                        TextField("Description", text: $stateMachine.description, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(2...4)
                    }

                    LabeledField(label: "Is Finite") {
                        Toggle("Is Finite", isOn: $stateMachine.isFinite)
                            .labelsHidden()
                    }
                }
            }

            GroupBox("States (\(stateMachine.states.count))") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(stateMachine.states) { state in
                        StateRow(state: state, stateMachine: stateMachine, viewModel: viewModel)
                    }

                    Button {
                        viewModel.addState(to: stateMachine)
                    } label: {
                        Label("Add State", systemImage: "plus.circle")
                    }
                }
            }

            GroupBox("Transitions (\(stateMachine.transitions.count))") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(stateMachine.transitions) { transition in
                        TransitionRow(transition: transition, stateMachine: stateMachine, viewModel: viewModel)
                    }

                    Button {
                        viewModel.addTransition(to: stateMachine)
                    } label: {
                        Label("Add Transition", systemImage: "plus.circle")
                    }
                    .disabled(stateMachine.states.isEmpty)
                }
            }
        }
    }
}

struct StateRow: View {
    @Bindable var state: EditableState
    var stateMachine: EditableStateMachine
    var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        HStack(spacing: 8) {
            TextField("Name", text: $state.name)
                .textFieldStyle(.roundedBorder)
                .frame(width: 150)

            // StateNumber property of the exported state.
            TextField("Number", value: $state.stateNumber, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: 60)
                .help("State number")

            Toggle("Initial", isOn: Binding(
                get: { state.isInitial },
                set: { viewModel.setInitialState(state, of: stateMachine, $0) }
            ))
            .help("The initial state is exported with InitialStateType")
            Toggle("Final", isOn: $state.isFinal)

            Spacer()

            Text(verbatim: state.nodeId)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)

            Button(role: .destructive) {
                viewModel.removeState(state, from: stateMachine)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete state and its transitions")
            .accessibilityLabel(Text("Delete state"))
        }
    }
}

struct TransitionRow: View {
    @Bindable var transition: EditableTransition
    var stateMachine: EditableStateMachine
    var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        HStack(spacing: 8) {
            TextField("Name", text: $transition.name)
                .textFieldStyle(.roundedBorder)
                .frame(width: 120)

            // Titles hidden (VoiceOver keeps them) so the popups get the full width.
            statePicker("From State", selection: $transition.fromState)

            Image(systemName: "arrow.right")
                .accessibilityHidden(true)

            statePicker("To State", selection: $transition.toState)

            Spacer()

            Button(role: .destructive) {
                viewModel.removeTransition(transition, from: stateMachine)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete transition")
            .accessibilityLabel(Text("Delete transition"))
        }
    }

    /// States are tagged by NodeId (every state has one); a value that names
    /// no state is shown as missing instead of leaving the picker blank.
    private func statePicker(_ title: LocalizedStringKey, selection: Binding<String>) -> some View {
        Picker(title, selection: selection) {
            Text("Select…").tag("")
            if !selection.wrappedValue.isEmpty && !stateMachine.states.contains(where: { $0.nodeId == selection.wrappedValue }) {
                Text("Missing: \(selection.wrappedValue)").tag(selection.wrappedValue)
            }
            ForEach(stateMachine.states.filter { !$0.nodeId.isEmpty }) { state in
                Text(verbatim: state.name).tag(state.nodeId)
            }
        }
        .labelsHidden()
        .frame(minWidth: 90, maxWidth: 160)
    }
}
