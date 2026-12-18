//
//  ProgramDetailView.swift
//  OPC_player
//
//  Program card with live state and all program methods as actions
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct ProgramDetailView: View {
    let program: MethodExplorerModel.Program
    let model: MethodExplorerModel
    let session: MethodCallSession
    let service: OPCUAService
    /// Read-only connection: every action stays off.
    var isReadOnly = false
    /// The session is interrupted: the state shown is the last one known.
    var isStale = false

    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                ProgramStateCard(program: program, state: model.programStates[program.id], isStale: isStale)

                SectionHeader("Actions", icon: "bolt.circle")
                if isReadOnly {
                    MethodReadOnlyNotice()
                }
                if program.methods.isEmpty {
                    Text("This program exposes no methods.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(program.methods) { item in
                    ProgramMethodRow(item: item, program: program, model: model,
                                     session: session, service: service, isReadOnly: isReadOnly)
                }
            }
            .padding(DesignTokens.Spacing.xl)
        }
        // Live state while visible through a hidden value watch (every
        // transition, also several per publish). Cancelling the task (view
        // closed, scene in the background) cancels the watch.
        .task(id: "\(program.id)|\(scenePhase == .background)") {
            guard scenePhase != .background else { return }
            await model.monitorProgramState(program, service: service)
        }
    }
}

/// Why calls are off on a read-only connection.
struct MethodReadOnlyNotice: View {
    var body: some View {
        Label("Read-only connection: method calls are turned off.", systemImage: "lock")
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DesignTokens.Spacing.md)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
            .accessibilityElement(children: .combine)
    }
}

// State card

enum ProgramStateStyle {
    /// From the state's identity (CurrentState/Id), not its localized name.
    static func color(for kind: ProgramStateKind) -> Color {
        switch kind {
        case .running: return .statusConnected
        case .suspended: return .orange
        case .halted: return .statusError
        case .ready: return .blue
        case .other: return .secondary
        }
    }

    /// Name only (no Id known).
    static func color(for state: String) -> Color {
        color(for: ProgramStateKind(stateId: nil, text: state))
    }
}

private struct ProgramStateCard: View {
    let program: MethodExplorerModel.Program
    let state: MethodExplorerModel.ProgramState?
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            HStack(spacing: DesignTokens.Spacing.md) {
                ZStack {
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                        .fill(Color.purple.opacity(0.12))
                        .frame(width: 46, height: 46)
                    Image(systemName: "gearshape.2")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.purple)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                    Text(verbatim: program.name)
                        .font(.title3)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    Text(verbatim: program.parentPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Text(verbatim: program.object.nodeId.toString())
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .textSelection(.enabled)
                }

                Spacer()

                if let state, let current = state.currentState {
                    Badge(verbatim: current, color: ProgramStateStyle.color(for: state.kind))
                        .accessibilityLabel(Text("Current state: \(current)"))
                }
            }

            Divider()

            if state?.hasStateVariables == false {
                Text("No CurrentState variable found, so the program state can't be shown.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: DesignTokens.Spacing.lg,
                     verticalSpacing: DesignTokens.Spacing.sm) {
                    GridRow {
                        Text("Current State")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let state {
                            Text(verbatim: state.currentState ?? "–")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(state.currentState == nil ? Color.secondary : ProgramStateStyle.color(for: state.kind))
                                .textSelection(.enabled)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    if program.lastTransitionId != nil || state?.lastTransition != nil {
                        GridRow {
                            Text("Last Transition")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack(spacing: DesignTokens.Spacing.sm) {
                                Text(verbatim: state?.lastTransition ?? "–")
                                    .font(.callout)
                                    .textSelection(.enabled)
                                if let time = state?.transitionTime {
                                    Text(time, format: .dateTime.hour().minute().second().secondFraction(.fractional(3)))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if let transitions = state?.recentTransitions, !transitions.isEmpty {
                        GridRow(alignment: .top) {
                            Text("Recent Transitions")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                                ForEach(transitions) { transition in
                                    HStack(spacing: DesignTokens.Spacing.sm) {
                                        Text(verbatim: transition.name)
                                        if let time = transition.time {
                                            Text(time, format: .dateTime.hour().minute().second().secondFraction(.fractional(3)))
                                                .monospacedDigit()
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .font(.caption)
                                }
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    if let type = program.object.typeDefinition {
                        GridRow {
                            Text("Type")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(verbatim: type == MethodExplorerModel.programStateMachineType
                                 ? "ProgramStateMachineType" : type.toString())
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }

            if isStale {
                Label("Stale: the connection is interrupted. The state updates after the reconnect.",
                      systemImage: "clock.badge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let error = state?.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(DesignTokens.Spacing.lg)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg)
                .strokeBorder(Color.primary.opacity(0.05), lineWidth: 0.5)
        )
    }
}

// Method action row

private struct ProgramMethodRow: View {
    let item: MethodExplorerModel.Item
    let program: MethodExplorerModel.Program
    let model: MethodExplorerModel
    let session: MethodCallSession
    let service: OPCUAService
    let isReadOnly: Bool

    @State private var isExpanded: Bool?
    @State private var isConfirming = false

    private var localName: String { MethodExplorerModel.localName(item.browseName).lowercased() }
    /// Halt and Reset change the program irreversibly; ask first.
    private var needsConfirmation: Bool { localName == "halt" || localName == "reset" }
    private var context: String { "\(program.parentPath) › \(program.name)" }

    var body: some View {
        let info = model.methodInfos[item.id]
        let flags = model.executableFlags[item.id]
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            HStack(spacing: DesignTokens.Spacing.md) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.orange)
                    .frame(width: 22)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                    Text(verbatim: item.displayName)
                        .font(.headline)
                    subtitle(info: info, flags: flags)
                }
                Spacer()
                trailing(info: info, flags: flags)
            }

            if let info, !info.inputArguments.isEmpty, isExpanded ?? (localName == "start") {
                Divider()
                MethodCallForm(method: info, session: session, service: service, context: context,
                               showsHeader: false,
                               executable: flags?.executable, userExecutable: flags?.userExecutable,
                               onCalled: { _ in refreshState() })
                    // Call is off on read-only connections (the form and the
                    // notice above say why); inputs stay editable.
            } else if let info, info.inputArguments.isEmpty, let outcome = session.outcome(for: info) {
                outcomeView(outcome, info: info)
            }
        }
        .padding(DesignTokens.Spacing.md)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
        .task(id: item.id) { await model.loadMethodInfo(item, service: service) }
        .confirmationDialog(Text("Call \(item.displayName) on \(program.name)?"),
                            isPresented: $isConfirming, titleVisibility: .visible) {
            Button(role: .destructive) {
                if let info { run(info) }
            } label: {
                Text(verbatim: item.displayName)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This changes the state of the program on the server.")
        }
    }

    private var icon: String {
        switch localName {
        case "start": return "play.fill"
        case "suspend": return "pause.fill"
        case "resume": return "playpause.fill"
        case "halt": return "stop.fill"
        case "reset": return "arrow.counterclockwise"
        default: return "function"
        }
    }

    @ViewBuilder
    private func subtitle(info: OPCUAMethodInfo?, flags: MethodExplorerModel.ExecutableFlags?) -> some View {
        if let info {
            let executable = flags?.executable ?? info.executable
            let userExecutable = flags?.userExecutable ?? info.userExecutable
            if !executable {
                Text("Not available in the current state (Executable = false)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !userExecutable {
                Text("Your user is not allowed to call this method (UserExecutable = false)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if info.inputArguments.isEmpty {
                Text("No input arguments")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("^[\(info.inputArguments.count) input argument](inflect: true)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if let error = model.methodInfoErrors[item.id] {
            Text(verbatim: error)
                .font(.caption)
                .foregroundStyle(Color.statusError)
                .lineLimit(2)
        } else {
            Text("Loading method info…")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func trailing(info: OPCUAMethodInfo?, flags: MethodExplorerModel.ExecutableFlags?) -> some View {
        if let info {
            let isCallable = (flags?.executable ?? info.executable) && (flags?.userExecutable ?? info.userExecutable)
            if info.inputArguments.isEmpty {
                Button {
                    if needsConfirmation { isConfirming = true } else { run(info) }
                } label: {
                    if session.isCalling(info) {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 16, height: 16)
                    } else {
                        Label {
                            Text(verbatim: item.displayName)
                        } icon: {
                            Image(systemName: icon)
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(needsConfirmation ? Color.statusError : Color.accentColor)
                .disabled(isReadOnly || !isCallable || session.isCalling(info))
                .help(isReadOnly ? Text("Read-only connection: method calls are turned off.")
                                 : Text("Call \(item.displayName)"))
            } else {
                let expanded = isExpanded ?? (localName == "start")
                Button {
                    withAnimation(DesignTokens.Animation.snappy) { isExpanded = !expanded }
                } label: {
                    Label {
                        expanded ? Text("Hide Inputs") : Text("Enter Inputs")
                    } icon: {
                        Image(systemName: expanded ? "chevron.up" : "slider.horizontal.3")
                    }
                }
                .buttonStyle(.bordered)
            }
        } else if model.methodInfoErrors[item.id] != nil {
            Button {
                Task { await model.loadMethodInfo(item, service: service, force: true) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Retry")
            .accessibilityLabel("Retry loading method info")
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func outcomeView(_ outcome: MethodCallSession.Outcome, info: OPCUAMethodInfo) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            if let error = outcome.errorMessage {
                Label(error, systemImage: "xmark.octagon.fill")
                    .font(.caption)
                    .foregroundStyle(Color.statusError)
                    .textSelection(.enabled)
            } else {
                Label("Called at \(outcome.date.formatted(date: .omitted, time: .standard))",
                      systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.statusConnected)
            }
            ForEach(Array(outcome.outputs.enumerated()), id: \.offset) { index, output in
                MethodOutputCard(index: index,
                                 argument: index < info.outputArguments.count ? info.outputArguments[index] : nil,
                                 value: output)
            }
        }
    }

    private func run(_ info: OPCUAMethodInfo) {
        guard !isReadOnly else { return }
        Task {
            await session.call(info, context: context, service: service)
            refreshState()
        }
    }

    private func refreshState() {
        Task { await model.refreshProgramState(program, service: service) }
    }
}
