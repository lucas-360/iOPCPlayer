//
//  MethodCallForm.swift
//  OPC_player
//
//  Typed input form, call button and decoded outputs for one method
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit

struct MethodCallForm: View {
    let method: OPCUAMethodInfo
    let session: MethodCallSession
    let service: OPCUAService
    /// Object path recorded in the call history.
    var context: String = ""
    var showsHeader = true
    /// Fresh Executable/UserExecutable values (they can change with a program's state).
    var executable: Bool? = nil
    var userExecutable: Bool? = nil
    var onCalled: ((Bool) -> Void)? = nil

    @State private var preparedKey: String?
    /// Mirror of `service.isReadOnly` (the service is not observed as a
    /// whole: it publishes every value change).
    @State private var isReadOnly = false
    /// A field holds text that doesn't parse (its last valid value is stale).
    @State private var hasInvalidInput = false

    private var key: String { MethodCallSession.key(for: method) }
    private var isPrepared: Bool { method.inputArguments.isEmpty || preparedKey == key }

    var body: some View {
        let errors = isPrepared ? inputErrors : []
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            if showsHeader {
                header
            }
            if !method.inputArguments.isEmpty {
                inputsSection(errors: errors)
                    .onPreferenceChange(InvalidInputKey.self) { hasInvalidInput = $0 }
            }
            callRow(hasErrors: errors.contains { $0 != nil } || (hasInvalidInput && !method.inputArguments.isEmpty))
            if let outcome = session.outcome(for: method) {
                outputSection(outcome)
            }
        }
        .task(id: key) { await prepare() }
        .onReceive(service.$isReadOnly) { isReadOnly = $0 }
    }

    // Header

    private var header: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack {
                Image(systemName: "function")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                (method.displayName.isEmpty ? Text("Method") : Text(verbatim: method.displayName))
                    .font(.headline)
                Spacer()
                MethodExecutableBadge(executable: isExecutable, userExecutable: isUserExecutable)
            }
            Text("Method ID: \(method.methodId.toString())")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text("Object ID: \(method.objectId.toString())")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }

    // Inputs

    private func inputsSection(errors: [String?]) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            SectionHeader("Input Arguments", icon: "arrow.right.circle",
                          action: { session.resetInputs(for: method) },
                          actionIcon: "arrow.counterclockwise", actionLabel: "Reset Inputs")
            if isPrepared {
                ForEach(Array(method.inputArguments.enumerated()), id: \.offset) { index, argument in
                    MethodArgumentEditor(argument: argument, index: index,
                                         value: binding(for: index),
                                         error: index < errors.count ? errors[index] : nil)
                }
            } else {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    ProgressView().controlSize(.small)
                    Text("Loading argument types…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var inputErrors: [String?] {
        let values = session.values(for: method)
        return method.inputArguments.enumerated().map { index, argument in
            let value = index < values.count ? values[index] : .null
            do {
                _ = try MethodCallSession.variant(for: argument, value: value)
                return nil
            } catch {
                return error.localizedDescription
            }
        }
    }

    private func binding(for index: Int) -> Binding<VariantValue> {
        Binding(
            get: { session.value(at: index, for: method) },
            set: { session.setValue($0, at: index, for: method) }
        )
    }

    // Call

    private var isExecutable: Bool { executable ?? method.executable }
    private var isUserExecutable: Bool { userExecutable ?? method.userExecutable }

    private func callRow(hasErrors: Bool) -> some View {
        let isCalling = session.isCalling(method)
        let blocked = blockedReason(hasErrors: hasErrors)
        return HStack(alignment: .center, spacing: DesignTokens.Spacing.md) {
            if let blocked {
                Label(blocked, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(action: call) {
                if isCalling {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 16, height: 16)
                } else {
                    Label("Call Method", systemImage: "play.fill")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(blocked != nil || !isPrepared || isCalling)
            // Same shortcut as Write in the Value tab.
            .keyboardShortcut(.return, modifiers: [.command])
            .help(blocked.map { Text(verbatim: $0) } ?? Text("Call the method with these inputs (⌘Return)"))
        }
    }

    private func blockedReason(hasErrors: Bool) -> String? {
        if !BrowserNodeActions.canCall(method.methodId, readOnly: isReadOnly) {
            return String(localized: "Read-only connection: method calls are turned off.")
        }
        if !isExecutable {
            return String(localized: "Not executable right now (Executable = false), e.g. in the current program state.")
        }
        if !isUserExecutable {
            return String(localized: "Your user is not allowed to call this method (UserExecutable = false).")
        }
        if hasErrors {
            return String(localized: "Correct the marked inputs first.")
        }
        return nil
    }

    private func call() {
        Task {
            let succeeded = await session.call(method, context: context, service: service)
            onCalled?(succeeded)
        }
    }

    private func prepare() async {
        let key = self.key
        let registry = CustomTypeRegistry.shared
        var seen: Set<String> = []
        for argument in method.inputArguments + method.outputArguments
        where seen.insert(argument.dataType.toString()).inserted {
            await registry.prepare(argument.dataType)
            if Task.isCancelled { return }
        }
        session.prepareInputs(for: method)
        preparedKey = key
    }

    // Outputs

    private func outputSection(_ outcome: MethodCallSession.Outcome) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            SectionHeader("Output", icon: "arrow.left.circle",
                          action: { session.clearOutcome(for: method) },
                          actionIcon: "xmark.circle", actionLabel: "Clear Output")
            if let error = outcome.errorMessage {
                Label(error, systemImage: "xmark.octagon.fill")
                    .font(.callout)
                    .foregroundStyle(Color.statusError)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DesignTokens.Spacing.md)
                    .background(Color.statusError.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
            } else {
                if let status = outcome.status, outcome.hasQualifiedStatus {
                    qualifiedStatus(status)
                }
                let notes = MethodCallSession.argumentNotes(outcome.inputArgumentResults,
                                                            arguments: method.inputArguments)
                if !notes.isEmpty {
                    argumentNotes(notes)
                }
                if outcome.outputs.isEmpty {
                    if outcome.hasQualifiedStatus {
                        Label("Executed without output values", systemImage: "checkmark.circle")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Label("Executed without output values", systemImage: "checkmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(Color.statusConnected)
                    }
                } else {
                    ForEach(Array(outcome.outputs.enumerated()), id: \.offset) { index, output in
                        MethodOutputCard(index: index,
                                         argument: index < method.outputArguments.count ? method.outputArguments[index] : nil,
                                         value: output)
                    }
                }
            }
            Text("Called at \(outcome.date.formatted(date: .omitted, time: .standard)), took \(outcome.duration.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow)))")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }
}

// Call status

extension MethodCallForm {
    /// Uncertain (warning) or Good with information: the call returned,
    /// but the server qualified the result.
    fileprivate func qualifiedStatus(_ status: OPCUAStatusCode) -> some View {
        let tint: Color = status.isUncertain ? .statusWarning : .statusConnected
        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Label {
                Text(status.isUncertain ? "The method returned an Uncertain status"
                                        : "The method returned a qualified Good status")
                    .fontWeight(.medium)
            } icon: {
                Image(systemName: status.isUncertain ? "exclamationmark.triangle.fill" : "info.circle.fill")
            }
            .foregroundStyle(tint)
            Text(verbatim: status.explained)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(DesignTokens.Spacing.md)
        .background(tint.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
        .accessibilityElement(children: .combine)
    }

    /// Input arguments the server reported a result for (other than Good).
    fileprivate func argumentNotes(_ notes: [MethodCallSession.ArgumentNote]) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text("Input Argument Results")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            ForEach(notes, id: \.index) { note in
                Label {
                    Text(verbatim: "#\(note.index + 1) \(note.name): \(note.status.explained)")
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: note.status.isBad ? "xmark.octagon.fill"
                          : (note.status.isUncertain ? "exclamationmark.triangle.fill" : "info.circle"))
                        .foregroundStyle(note.status.isBad ? Color.statusError
                                         : (note.status.isUncertain ? Color.statusWarning : Color.secondary))
                }
                .font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// Executable state

struct MethodExecutableBadge: View {
    let executable: Bool
    let userExecutable: Bool

    var body: some View {
        if executable && userExecutable {
            Label("Executable", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(Color.statusConnected)
        } else {
            Label("Not Executable", systemImage: "xmark.circle.fill")
                .font(.caption)
                .foregroundStyle(Color.statusError)
                .help(executable
                      ? Text("UserExecutable = false")
                      : Text("Executable = false"))
        }
    }
}

// Argument editor

private struct MethodArgumentEditor: View {
    let argument: OPCUAArgument
    let index: Int
    @Binding var value: VariantValue
    let error: String?

    private var dataTypeId: String { argument.dataType.toString() }
    private var name: String { MethodCallSession.argumentName(argument, at: index) }

    var body: some View {
        let typeLabel = MethodValueFormatting.typeLabel(dataTypeId, valueRank: argument.valueRank)
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text(verbatim: "#\(index + 1)")
                    .font(.caption2)
                    .fontWeight(.bold)
                    .foregroundStyle(.white)
                    .padding(.horizontal, DesignTokens.Spacing.sm)
                    .padding(.vertical, DesignTokens.Spacing.xxs)
                    .background(Color.accentColor)
                    .clipShape(Capsule())
                    .accessibilityHidden(true)
                Text(verbatim: name)
                    .font(.subheadline)
                    .fontWeight(.medium)
                Spacer()
                Badge(verbatim: typeLabel, color: .blue, style: .subtle)
            }

            if !argument.description.isEmpty {
                Text(verbatim: argument.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if CustomTypeRegistry.shared.layout(for: dataTypeId) == nil {
                TextField("Value", text: Binding(
                    get: { value.plainText },
                    set: { value = $0.isEmpty ? .null : .string($0) }))
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
                    .accessibilityLabel(Text(verbatim: name))
                (argument.valueRank >= 0
                    ? Text("The type definition is not available; enter the elements separated by ; or new lines.")
                    : Text("The type definition is not available; the text is checked against the basic type."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                VariantValueEditor(value: $value, dataTypeId: dataTypeId, valueRank: argument.valueRank)
                    .environment(\.valueEditorLabel, name)
            }

            if let error {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.statusError)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(DesignTokens.Spacing.md)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                .strokeBorder(error == nil ? Color.clear : Color.statusError.opacity(0.5), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Argument \(index + 1): \(name), type \(typeLabel)"))
    }
}

// Output card

struct MethodOutputCard: View {
    let index: Int
    let argument: OPCUAArgument?
    let value: OPCUAVariant

    var body: some View {
        let display = value.typedValue.displayValue(forDataType: argument?.dataType.toString())
        let name = argument.map { MethodCallSession.argumentName($0, at: index) }
            ?? String(localized: "Output \(index + 1)")
        let typeLabel = argument.map { MethodValueFormatting.typeLabel($0.dataType.toString(), valueRank: $0.valueRank) }
            ?? value.builtinType.displayName
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text(verbatim: "#\(index + 1)")
                    .font(.caption2)
                    .fontWeight(.bold)
                    .foregroundStyle(.white)
                    .padding(.horizontal, DesignTokens.Spacing.sm)
                    .padding(.vertical, DesignTokens.Spacing.xxs)
                    .background(Color.filledBadgeBackground(.statusConnected))
                    .clipShape(Capsule())
                    .accessibilityHidden(true)
                Text(verbatim: name)
                    .font(.subheadline)
                    .fontWeight(.medium)
                Spacer()
                Badge(verbatim: typeLabel, color: .statusConnected, style: .subtle)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(display.description, forType: .string)
                    ToastManager.shared.success(String(localized: "toast.copied"),
                                                message: String(localized: "toast.copied.message"))
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Copy value")
                .accessibilityLabel("Copy result value")
            }
            VariantValueTree(value: display, typeName: "")
        }
        .padding(DesignTokens.Spacing.md)
        .background(Color.statusConnected.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Result \(index + 1): \(name)"))
    }
}
