//
//  DataPointWriteSheet.swift
//  OPC_player
//
//  Writes a value of any data type (structures, enumerations, arrays) to a node
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

/// Node the write sheet edits.
struct NodeWriteTarget: Identifiable, Hashable {
    let nodeId: OPCUANodeId
    let displayName: String
    var id: String { nodeId.toString() }
}

struct DataPointWriteSheet: View {
    let target: NodeWriteTarget
    let source: any NodeWriteSource

    @Environment(\.dismiss) private var dismiss
    @State private var value: VariantValue = .null
    @State private var details: DataPointDetails?
    /// Why the details could not be read (Write stays off then).
    @State private var detailError: String?
    /// ValueRank the editor and encoder use (>= 1 array, -1 scalar).
    @State private var editRank: Int32 = -1
    /// Type the editor shows; BaseDataType when the server type can't be resolved.
    @State private var editorTypeId: String?
    /// The value the form started from (its status and source time are shown).
    @State private var current: OPCUADataValue?
    /// Reading the current value failed; the form holds default values.
    @State private var readError: String?
    @State private var isPreparing = true
    @State private var isWriting = false
    @State private var errorMessage: String?
    /// A field holds text that doesn't parse (its last valid value is stale).
    @State private var hasInvalidInput = false
    /// The current value couldn't be decoded; the form holds default values.
    @State private var startedFromDefaults = false
    /// Parts of the current value are undecoded and written back unchanged.
    @State private var hasUndecodedParts = false
    /// The read succeeded but returned no value; the form holds default values.
    @State private var valueMissing = false
    /// Status name of a start value that is not Good (nil when Good).
    @State private var startStatus: String?
    @State private var confirmDefaultsWrite = false

    /// Data Points window: details come from (and refresh) the model.
    init(row: DataPointRow, model: DataPointExplorerModel) {
        target = NodeWriteTarget(nodeId: row.nodeId, displayName: row.name)
        source = model
    }

    /// Any node of a connection (Data Monitor, browser).
    init(nodeId: OPCUANodeId, displayName: String, service: OPCUAService) {
        target = NodeWriteTarget(nodeId: nodeId, displayName: displayName)
        source = ServiceNodeWriteSource(service: service)
    }

    init(target: NodeWriteTarget, source: any NodeWriteSource) {
        self.target = target
        self.source = source
    }

    private var registry: CustomTypeRegistry { source.typeRegistry }

    /// The form does not hold the server's current value.
    /// The form does not hold a good current value of the server.
    private var needsDefaultsConfirmation: Bool {
        startedFromDefaults || valueMissing || readError != nil || startStatus != nil
    }

    /// Visible reason when Write is off.
    private var disabledReason: Text? {
        if source.isReadOnly { return Text("Read-only connection: writing is turned off.") }
        if isPreparing || isWriting { return nil }
        if details?.dataTypeId == nil { return Text("The data type is unknown, so the value can't be encoded.") }
        if hasInvalidInput { return Text("Correct the marked inputs first.") }
        return nil
    }

    private var confirmationTitle: LocalizedStringKey {
        startedFromDefaults || valueMissing || readError != nil ? "Write default values?" : "Write this value?"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            header
            Divider()
            editor
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
                    .textSelection(.enabled)
            }
            if let disabledReason {
                Label { disabledReason } icon: { Image(systemName: "info.circle") }
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button {
                    Task { await prepare() }
                } label: {
                    Label("Reload Current Value", systemImage: "arrow.clockwise")
                }
                .disabled(isPreparing || isWriting)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Write") {
                    if needsDefaultsConfirmation {
                        confirmDefaultsWrite = true
                    } else {
                        Task { await write() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(source.isReadOnly || isPreparing || isWriting || details?.dataTypeId == nil || hasInvalidInput)
                .help(disabledReason ?? Text("Write the value to the server"))
            }
        }
        .confirmationDialog(confirmationTitle, isPresented: $confirmDefaultsWrite) {
            Button("Write", role: .destructive) { Task { await write() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            if readError != nil {
                Text("The current value could not be read. Every field you didn't change is written with its default value.")
            } else if valueMissing {
                Text("The server returned no current value (\(startStatus ?? String(localized: "Good"))). Every field you didn't change is written with its default value.")
            } else if startedFromDefaults {
                Text("The current value could not be decoded. Every field you didn't change is written with its default value.")
            } else if let startStatus {
                Text("The form started from a value with status \(startStatus). Every field you didn't change is written as shown.")
            }
        }
        .padding(DesignTokens.Spacing.xl)
        .frame(minWidth: 480, idealWidth: 560, minHeight: 260)
        .task { await prepare() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text("Write Value")
                .font(.title3.weight(.semibold))
            Text(verbatim: target.displayName)
                .font(.headline)
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text(verbatim: target.id)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if let typeId = details?.dataTypeId {
                    let name = source.typeName(for: typeId)
                    let isCustom = OPCUANodeId.parse(typeId).map { $0.namespaceIndex != 0 } ?? false
                    Badge(verbatim: editRank >= 1 ? "\(name)[]" : name,
                          color: isCustom ? .purple : .accentColor, style: .subtle)
                }
            }
            if let current, !isPreparing {
                // What the form started from: status and age of the value.
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Circle()
                        .fill(current.status.isGood ? Color.statusConnected
                              : (current.status.isBad ? Color.statusError : Color.statusWarning))
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(current.status.isGood ? String(localized: "Good") : current.status.name)
                    if let time = current.sourceTimestamp {
                        Text("Source time \(time.formatted(date: .abbreviated, time: .standard))")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
            }
            if let description = details?.description, !description.isEmpty {
                Text(verbatim: description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var editor: some View {
        if isPreparing {
            HStack(spacing: DesignTokens.Spacing.sm) {
                ProgressView()
                    .controlSize(.small)
                Text("Reading the current value…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 80)
        } else if let details, let typeId = details.dataTypeId {
            if details.access != .unknown && details.access != .unreadable && !details.access.isWritable {
                Label("The server reports this data point as read-only. The write will probably be rejected.",
                      systemImage: "lock")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            if let readError {
                Label("The current value could not be read (\(readError)). The form starts with default values.",
                      systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            } else if valueMissing {
                Label("The server returned no current value; the form starts with default values.",
                      systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            } else if startedFromDefaults {
                Label("The current value could not be decoded; the form starts with default values.",
                      systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            } else if hasUndecodedParts {
                Label("Some parts of the value could not be decoded; they are written back unchanged.",
                      systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                VariantValueEditor(value: $value, dataTypeId: editorTypeId ?? typeId, valueRank: editRank)
                    .environment(\.valueEditorLabel, target.displayName)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, DesignTokens.Spacing.xs)
                    .onPreferenceChange(InvalidInputKey.self) { hasInvalidInput = $0 }
            }
            .frame(minHeight: 60, idealHeight: 200, maxHeight: 420)
        } else {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Label("The data type of this data point could not be read.", systemImage: "questionmark.circle")
                    .foregroundStyle(.secondary)
                if let detailError {
                    Text(verbatim: detailError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 80)
        }
    }

    /// Reads type, access and current value fresh from the server; the editor
    /// starts with the current value, never with a cached one.
    private func prepare() async {
        isPreparing = true
        errorMessage = nil
        detailError = nil
        readError = nil
        startedFromDefaults = false
        hasUndecodedParts = false
        valueMissing = false
        startStatus = nil
        current = nil
        do {
            details = try await source.refreshDetails(of: target.nodeId)
        } catch {
            details = nil
            detailError = error.localizedDescription
        }
        var fresh: OPCUADataValue?
        do {
            fresh = try await source.readCurrentValue(of: target.nodeId)
        } catch {
            readError = error.localizedDescription
        }
        current = fresh
        // Bad or Uncertain (waiting for data, out of service): Write asks first.
        if let fresh, !fresh.status.isGood { startStatus = fresh.status.name }
        if let typeId = details?.dataTypeId {
            await registry.resolve(typeId)
            // Unresolvable type: free typed input; encoding then follows the value.
            editorTypeId = registry.layout(for: typeId) == nil ? "i=24" : typeId
            let rank = details?.valueRank ?? -1
            if let fresh, fresh.hasValue {
                await registry.prepare(fresh.value.typedValue)
                // ValueRank 0/-2/-3 allow both shapes: follow the current value.
                editRank = rank >= 1 || (rank != -1 && fresh.value.isArray) ? max(rank, 1) : -1
                let resolved = fresh.value.typedValue.resolved
                // Undecodable structure: the editor would silently fill in defaults.
                startedFromDefaults = editorTypeId != "i=24" && resolved.containsUndecoded
                hasUndecodedParts = !startedFromDefaults && resolved.containsUndecodedParts
                value = startedFromDefaults ? registry.defaultValue(for: typeId, valueRank: editRank) : resolved
            } else {
                // A read that returned no value (write-only node, no data yet).
                valueMissing = fresh != nil
                editRank = rank >= 1 ? rank : -1
                value = registry.defaultValue(for: typeId, valueRank: editRank)
            }
        }
        isPreparing = false
    }

    private func write() async {
        guard let details, let typeId = details.dataTypeId else { return }
        isWriting = true
        errorMessage = nil
        do {
            let variant = try OPCUAVariant.typed(value, dataTypeId: typeId, valueRank: editRank)
            try await source.write(variant, to: target.nodeId)
            ToastManager.shared.success(String(localized: "Value written"), message: target.displayName)
            isWriting = false
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
            isWriting = false
        }
    }
}
