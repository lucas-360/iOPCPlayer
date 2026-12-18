//
//  ProfessionalEditorRowViews.swift
//  OPC_player
//
//  Row views for the Professional NodeSet Editor
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct TypeRow: View {
    let name: String
    let nodeId: String
    let icon: String
    let color: Color

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                // Type names are long single words: shorten in the middle
                // instead of breaking them; the full name is in the tooltip.
                Text(verbatim: name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(name)
                Text(verbatim: nodeId)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(nodeId)
            }

            Spacer()
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

struct MethodRow: View {
    let method: EditableNode

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "function")
                .foregroundStyle(.orange)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: method.displayName)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(method.displayName)

                HStack(spacing: 4) {
                    Text("In: \(method.inputArguments.count)")
                        .font(.caption2)
                        .padding(.horizontal, 4)
                        .background(Color.blue.opacity(0.1))
                        .clipShape(Capsule())

                    Text("Out: \(method.outputArguments.count)")
                        .font(.caption2)
                        .padding(.horizontal, 4)
                        .background(Color.green.opacity(0.1))
                        .clipShape(Capsule())
                }
            }

            Spacer()
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

struct StateMachineRow: View {
    let stateMachine: EditableStateMachine

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.swap")
                .foregroundStyle(.green)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: stateMachine.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(stateMachine.name)

                HStack(spacing: 4) {
                    Text("\(stateMachine.states.count) states")
                        .font(.caption2)
                    Text("\(stateMachine.transitions.count) transitions")
                        .font(.caption2)
                }
                .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

struct ProgramRow: View {
    let program: EditableProgram

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: program.programType.iconName)
                .foregroundStyle(.blue)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: program.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(program.name)

                HStack(spacing: 4) {
                    Text(program.programType.localizedLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    Text(program.currentState.localizedLabel)
                        .font(.caption2)
                        .padding(.horizontal, 4)
                        .background(Color.green.opacity(0.1))
                        .clipShape(Capsule())
                }
            }

            Spacer()
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

struct StatRow: View {
    let label: LocalizedStringKey
    let value: String

    var body: some View {
        HStack {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer()
            Text(verbatim: value)
                .fontWeight(.medium)
        }
        .font(.caption)
    }
}
