//
//  HistoryValueEditSheet.swift
//  OPC_player
//
//  Insert or replace one value in the server's history (HistoryUpdate) with
//  the node's real data type and an explicit source timestamp.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct HistoryValueEditSheet: View {
    enum Mode: Equatable {
        case insert
        /// Replaces the stored value at exactly this source timestamp.
        case replace(Date)
    }

    let nodeId: OPCUANodeId
    let mode: Mode
    /// Prefill (the value of the selected history row for Replace).
    var initialValue: OPCUAVariant?
    let service: OPCUAService
    var onDone: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var info: OPCUANodeInfo?
    @State private var value: VariantValue = .null
    @State private var editRank: Int32 = -1
    @State private var editorTypeId: String?
    @State private var typeName = ""
    @State private var sourceTime = Date()
    @State private var milliseconds = 0
    @State private var isPreparing = true
    @State private var isWriting = false
    @State private var hasInvalidInput = false
    @State private var errorMessage: String?
    @State private var confirmWrite = false

    private var registry: CustomTypeRegistry { CustomTypeRegistry.shared }

    /// Source time sent to the server (whole seconds from the picker plus ms).
    private var effectiveTime: Date {
        switch mode {
        case .replace(let time):
            return time
        case .insert:
            let seconds = sourceTime.timeIntervalSince1970.rounded(.down)
            return Date(timeIntervalSince1970: seconds + Double(milliseconds) / 1000)
        }
    }

    private var isReplace: Bool { mode != .insert }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(isReplace ? "Replace History Value" : "Insert History Value")
                    .font(.title3.weight(.semibold))
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Text(verbatim: nodeId.toString())
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if !typeName.isEmpty {
                        Badge(verbatim: editRank >= 1 ? "\(typeName)[]" : typeName, color: .accentColor, style: .subtle)
                    }
                }
            }
            Divider()
            timeSection
            editor
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
                    .textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isReplace ? "Replace…" : "Insert…") { confirmWrite = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(isPreparing || isWriting || editorTypeId == nil || hasInvalidInput)
                    .help(hasInvalidInput ? Text("Correct the marked inputs first.") : Text("Write the value into the server's history"))
            }
        }
        .padding(DesignTokens.Spacing.xl)
        .frame(minWidth: 480, idealWidth: 560, minHeight: 300)
        .task { await prepare() }
        .confirmationDialog(isReplace ? "Replace the value in the server's history?" : "Insert the value into the server's history?",
                            isPresented: $confirmWrite, titleVisibility: .visible) {
            Button(isReplace ? "Replace" : "Insert", role: .destructive) { Task { await write() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(nodeId.toString()) at \(HistoryTimestamp.string(from: effectiveTime)) (UTC). The archive of the plant is changed; this can't be undone.")
        }
    }

    @ViewBuilder
    private var timeSection: some View {
        switch mode {
        case .replace(let time):
            LabeledContent("Source time") {
                Text(time, format: .dateTime.year().month().day().hour().minute().second().secondFraction(.fractional(3)))
                    .monospacedDigit()
                    .textSelection(.enabled)
            }
            .help("Replace only changes a value stored at exactly this timestamp.")
        case .insert:
            LabeledContent("Source time") {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    DatePicker("Source time", selection: $sourceTime, displayedComponents: [.date, .hourAndMinute])
                        .labelsHidden()
                    Stepper(value: $milliseconds, in: 0...999) {
                        Text("\(milliseconds) ms")
                            .monospacedDigit()
                    }
                    Button("Now") {
                        sourceTime = Date()
                        milliseconds = Int(Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1) * 1000)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var editor: some View {
        if isPreparing {
            HStack(spacing: DesignTokens.Spacing.sm) {
                ProgressView()
                    .controlSize(.small)
                Text("Reading the data type…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 80)
        } else if let typeId = editorTypeId {
            if let info, info.accessLevel & 0x08 == 0 {
                Label("The node does not allow history updates (AccessLevel HistoryWrite is not set). The server will probably reject the change.",
                      systemImage: "lock")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            ScrollView {
                VariantValueEditor(value: $value, dataTypeId: typeId, valueRank: editRank)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, DesignTokens.Spacing.xs)
                    .onPreferenceChange(InvalidInputKey.self) { hasInvalidInput = $0 }
            }
            .frame(minHeight: 60, idealHeight: 180, maxHeight: 380)
        } else {
            Label("The data type of this node could not be read.", systemImage: "questionmark.circle")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 80)
        }
    }

    /// Reads DataType and ValueRank so the value is sent with the node's type
    /// (never as text into a numeric archive).
    private func prepare() async {
        isPreparing = true
        errorMessage = nil
        do {
            let nodeInfo = try await service.readNodeInfo(of: nodeId)
            info = nodeInfo
            guard let dataType = nodeInfo.dataType else {
                isPreparing = false
                return
            }
            let typeId = dataType.toString()
            await registry.resolve(typeId)
            // Unresolvable type: free typed input; encoding then follows the value.
            editorTypeId = registry.layout(for: typeId) == nil ? "i=24" : typeId
            typeName = registry.builtinType(for: typeId)?.displayName ?? typeId
            let rank = nodeInfo.valueRank
            let seed = initialValue ?? nodeInfo.value?.value
            if let seed, !(seed.typedValue.isNull) {
                await registry.prepare(seed.typedValue)
                editRank = rank >= 1 || (rank != -1 && seed.isArray) ? max(rank, 1) : -1
                value = seed.typedValue.resolved
            } else {
                editRank = rank >= 1 ? rank : -1
                value = registry.defaultValue(for: typeId, valueRank: editRank)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isPreparing = false
    }

    private func write() async {
        guard let typeId = info?.dataType?.toString() else { return }
        isWriting = true
        errorMessage = nil
        do {
            let variant = try OPCUAVariant.typed(value, dataTypeId: typeId, valueRank: editRank)
            switch mode {
            case .insert:
                try await service.historyUpdateInsert(nodeId: nodeId, value: variant, sourceTime: effectiveTime)
            case .replace(let time):
                try await service.historyUpdateReplace(nodeId: nodeId, value: variant, sourceTime: time)
            }
            ToastManager.shared.success(isReplace ? String(localized: "History value replaced")
                                                  : String(localized: "History value inserted"))
            isWriting = false
            onDone()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
            isWriting = false
        }
    }
}
