//
//  MethodCallHistoryView.swift
//  OPC_player
//
//  Call history of the Methods & Programs window with repeat
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct MethodCallHistoryView: View {
    let session: MethodCallSession
    let service: OPCUAService
    /// Server the calls were made on; repeats are blocked on any other.
    var historyEndpoint: String? = nil
    /// Read-only connection: repeats are off (inputs can still be reused).
    var isReadOnly = false
    /// Selects the method (and its inputs) in the window.
    var onShowMethod: ((MethodCallSession.Record) -> Void)? = nil

    /// The connection now talks to another server than the history's.
    private var isOtherServer: Bool {
        guard let historyEndpoint else { return false }
        return service.endpointUrl != historyEndpoint
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Call History")
                    .font(.headline)
                Spacer()
                Button {
                    session.clearHistory()
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .disabled(session.history.isEmpty)
                .help("Clear History")
                .accessibilityLabel("Clear History")
            }
            .padding(DesignTokens.Spacing.md)

            Divider()

            if isOtherServer {
                Label("These calls were made on another server. They can't be repeated here.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(DesignTokens.Spacing.md)
                Divider()
            } else if isReadOnly {
                Label("Read-only connection: calls can't be repeated.", systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(DesignTokens.Spacing.md)
                Divider()
            }

            if session.history.isEmpty {
                EmptyStateView(icon: "clock.arrow.circlepath", title: "No Calls Yet",
                               message: "Calls made in this window appear here and can be repeated.")
            } else {
                List(session.history) { record in
                    MethodHistoryRow(record: record, session: session, service: service,
                                     server: historyEndpoint ?? service.endpointUrl ?? "",
                                     canRepeat: !isOtherServer, isReadOnly: isReadOnly,
                                     onShowMethod: onShowMethod)
                }
                .listStyle(.inset)
            }
        }
    }
}

private struct MethodHistoryRow: View {
    let record: MethodCallSession.Record
    let session: MethodCallSession
    let service: OPCUAService
    /// Endpoint of the server the call ran on (shown before a repeat).
    let server: String
    let canRepeat: Bool
    let isReadOnly: Bool
    let onShowMethod: ((MethodCallSession.Record) -> Void)?

    @State private var isExpanded = false
    /// Repeats run on the server again (also Halt/Reset); ask first.
    @State private var isConfirmingRepeat = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            details
        } label: {
            HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                resultIcon
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                    Text(verbatim: record.method.displayName)
                        .font(.callout.weight(.semibold))
                    if !record.context.isEmpty {
                        Text(verbatim: record.context)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    Text("\(record.date.formatted(date: .omitted, time: .standard)), \(record.duration.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow)))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    if let error = record.errorMessage {
                        Text(verbatim: error)
                            .font(.caption2)
                            .foregroundStyle(Color.statusError)
                            .lineLimit(2)
                    } else if record.hasQualifiedStatus, let status = record.status {
                        Text(verbatim: status.explained)
                            .font(.caption2)
                            .foregroundStyle(Color.statusWarning)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: DesignTokens.Spacing.xs)
                Button { isConfirmingRepeat = true } label: {
                    if session.isCalling(record.method) {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(!canCall || session.isCalling(record.method))
                .help(isReadOnly ? Text("Read-only connection: method calls are turned off.") : Text("Repeat Call"))
                .accessibilityLabel("Repeat Call")
            }
        }
        .contextMenu {
            Button("Repeat Call…") { isConfirmingRepeat = true }
                .disabled(!canCall)
            Button("Use These Inputs") {
                session.setValues(record.inputs, for: record.method)
                onShowMethod?(record)
            }
            .disabled(!canRepeat || record.inputs.isEmpty)
            Button("Show Method") { onShowMethod?(record) }
        }
        .confirmationDialog(Text("Call \(record.method.displayName) again?"),
                            isPresented: $isConfirmingRepeat, titleVisibility: .visible) {
            Button("Call Method", action: repeatCall)
                .disabled(!canCall)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(record.context.isEmpty
                 ? "The method runs on the server again with the same inputs.\nServer: \(server)"
                 : "The method runs on \(record.context) again with the same inputs.\nServer: \(server)")
        }
    }

    /// Good, qualified (Uncertain, GoodClamped …) or failed.
    @ViewBuilder
    private var resultIcon: some View {
        if !record.succeeded {
            Image(systemName: "xmark.octagon.fill")
                .foregroundStyle(Color.statusError)
                .accessibilityLabel(Text("Failed"))
        } else if record.hasQualifiedStatus {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.statusWarning)
                .accessibilityLabel(Text("Succeeded with a qualified status"))
        } else {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Color.statusConnected)
                .accessibilityLabel(Text("Succeeded"))
        }
    }

    @ViewBuilder
    private var details: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            let notes = MethodCallSession.argumentNotes(record.inputArgumentResults,
                                                        arguments: record.method.inputArguments)
            if !notes.isEmpty {
                Text("Input Argument Results")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(notes, id: \.index) { note in
                    Label {
                        Text(verbatim: "\(note.name): \(note.status.explained)")
                    } icon: {
                        Image(systemName: note.status.isBad ? "xmark.octagon" : "exclamationmark.triangle")
                            .foregroundStyle(note.status.isBad ? Color.statusError : Color.statusWarning)
                            .accessibilityHidden(true)
                    }
                    .font(.caption)
                    .textSelection(.enabled)
                }
            }
            if !record.inputs.isEmpty {
                Text("Inputs")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(Array(record.inputs.enumerated()), id: \.offset) { index, input in
                    let argument = index < record.method.inputArguments.count ? record.method.inputArguments[index] : nil
                    VariantValueTree(
                        value: input.displayValue(forDataType: argument?.dataType.toString()),
                        name: argument.map { MethodCallSession.argumentName($0, at: index) },
                        typeName: "", initiallyExpanded: false)
                }
            }
            if !record.outputs.isEmpty {
                Text("Outputs")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(Array(record.outputs.enumerated()), id: \.offset) { index, output in
                    let argument = index < record.method.outputArguments.count ? record.method.outputArguments[index] : nil
                    VariantValueTree(
                        value: output.typedValue.displayValue(forDataType: argument?.dataType.toString()),
                        name: argument.map { MethodCallSession.argumentName($0, at: index) },
                        typeName: "", initiallyExpanded: false)
                }
            } else if record.succeeded {
                Text("No output values")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, DesignTokens.Spacing.xs)
    }

    /// Same server and a connection that may call methods.
    private var canCall: Bool { canRepeat && !isReadOnly }

    private func repeatCall() {
        guard canCall else { return }
        Task {
            await session.call(record.method, inputs: record.inputs, context: record.context, service: service)
        }
    }
}
