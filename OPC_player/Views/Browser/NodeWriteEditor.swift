//
//  NodeWriteEditor.swift
//  OPC_player
//
//  Write editors of the Value tab: a validated text/Boolean editor for
//  simple values and a typed form for structures, enumerations and arrays
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

/// Editable text for a value, in the forms OPCUAValueParser reads back
/// (ISO 8601 dates, 0x hex ByteStrings, "; "-separated arrays). Nil when
/// the value has no faithful text form (the field then starts empty).
enum ValueEditText {
    /// ByteStrings above this size are not put into a text field.
    static let maxByteStringLength = 4_096

    static func text(for value: VariantValue) -> String? {
        switch value {
        case .array(let items):
            var parts: [String] = []
            parts.reserveCapacity(items.count)
            for item in items {
                // Separators inside an element can't be expressed in the list syntax.
                guard let part = element(item), !part.contains(";"), !part.contains("\n") else { return nil }
                parts.append(part)
            }
            return parts.joined(separator: "; ")
        default:
            return element(value)
        }
    }

    private static func element(_ value: VariantValue) -> String? {
        switch value {
        case .null: return ""
        case .boolean(let v): return v ? "true" : "false"
        case .sbyte, .byte, .int16, .uint16, .int32, .uint32, .int64, .uint64, .float, .double:
            return value.description
        case .string(let s), .localizedText(let s), .qualifiedName(let s), .nodeId(let s), .guid(let s):
            return s
        case .dateTime(let date):
            return date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        case .byteString(let data):
            guard data.count <= maxByteStringLength else { return nil }
            return "0x" + data.map { String(format: "%02X", $0) }.joined()
        case .statusCode(let code):
            return String(format: "0x%08X", code)
        case .array, .extensionObject, .structure, .enumeration, .opaque:
            return nil
        }
    }
}

/// Shape of a multi-dimensional value for the matrix editor.
enum MatrixShape {
    /// The value's ArrayDimensions, else the node's declared ones when every
    /// length is known; nil for scalars, one-dimensional arrays and ValueRanks
    /// that allow no matrix (-1 Scalar, 1 OneDimension, -3 ScalarOrOneDimension).
    static func dimensions(value: [UInt32]?, declared: [UInt32], valueRank: Int32) -> [Int32]? {
        guard valueRank >= 2 || valueRank == 0 || valueRank == -2 else { return nil }
        func converted(_ dims: [UInt32]) -> [Int32]? {
            guard dims.count > 1, dims.allSatisfy({ $0 > 0 }) else { return nil }
            let mapped = dims.compactMap { Int32(exactly: $0) }
            return mapped.count == dims.count ? mapped : nil
        }
        if let value, let shape = converted(value) { return shape }
        // A declared shape only applies to the matching ValueRank.
        guard valueRank >= 2, declared.count == Int(valueRank) else { return nil }
        return converted(declared)
    }

    /// Shape for the editor: the live one, else the last known shape of
    /// the same node. A refresh without a value (Bad status) must not drop
    /// the matrix editor and the user's unsent edits with it.
    static func retained(live: [Int32]?, kept: (nodeId: OPCUANodeId, shape: [Int32])?,
                         nodeId: OPCUANodeId) -> [Int32]? {
        if let live { return live }
        guard let kept, kept.nodeId == nodeId else { return nil }
        return kept.shape
    }

    /// Number of elements of `shape`; nil when it is empty, has a
    /// non-positive length or exceeds `limit` (no huge default matrices).
    static func elementCount(_ shape: [Int32], limit: Int = 10_000) -> Int? {
        guard !shape.isEmpty else { return nil }
        var count = 1
        for length in shape {
            guard length > 0 else { return nil }
            let (product, overflow) = count.multipliedReportingOverflow(by: Int(length))
            guard !overflow, product <= limit else { return nil }
            count = product
        }
        return count
    }
}

// Write Value View

struct WriteValueView: View {
    @Environment(MainViewModel.self) private var viewModel
    let info: OPCUANodeInfo
    var currentValue: OPCUADataValue? = nil
    @State private var newValue: String = ""
    @State private var boolValue = false
    /// The user changed the input; refreshed values no longer overwrite it.
    @State private var hasEdited = false
    @State private var isWriting: Bool = false
    @State private var preparedNodeId: OPCUANodeId?
    /// Last matrix shape seen for the node (see `MatrixShape.retained`).
    @State private var keptShape: KeptShape?
    @State private var lastWrite: WriteReceipt?
    @State private var confirmResize = false

    struct KeptShape: Equatable {
        let nodeId: OPCUANodeId
        let shape: [Int32]
    }

    /// Confirmation of the last successful write, with the value it replaced.
    struct WriteReceipt {
        let date: Date
        let previous: OPCUAVariant?
    }

    private var registry: CustomTypeRegistry { CustomTypeRegistry.shared }
    private var value: OPCUAVariant? { (currentValue ?? info.value)?.value }
    private var isArray: Bool { info.valueRank >= 0 || (value?.isArray ?? false) }

    /// Input editor for simple types; simple subtypes use their builtin base.
    private var inputType: OPCUAInputType {
        if let dataType = info.dataType, let builtin = registry.builtinType(for: dataType.toString()) {
            return OPCUAInputType.from(dataTypeString: builtin.displayName)
        }
        return OPCUAInputType.from(dataTypeString: info.dataTypeString)
    }

    private var isBooleanScalar: Bool { inputType == .boolean && !isArray }

    /// Matrix shape of the current value (or the declared one).
    private var liveMatrixShape: [Int32]? {
        MatrixShape.dimensions(value: value?.arrayDimensions, declared: info.arrayDimensions,
                               valueRank: info.valueRank)
    }

    /// The live shape, else the one this node had before (keeps the editor
    /// and its draft across a refresh without a value).
    private var matrixShape: [Int32]? {
        MatrixShape.retained(live: liveMatrixShape, kept: keptShape.map { ($0.nodeId, $0.shape) },
                             nodeId: info.nodeId)
    }

    private var declaredTypeLabel: String {
        let dims = matrixShape.map { $0.map { UInt32($0) } } ?? []
        return info.dataType.map {
            MethodValueFormatting.typeLabel($0.toString(), valueRank: info.valueRank, arrayDimensions: dims)
        } ?? info.dataTypeString
    }

    /// Type definitions are loaded (the task below finished for this node),
    /// so structures don't start from defaults while dependencies load.
    private var isPrepared: Bool {
        preparedNodeId == info.nodeId || info.dataType == nil
    }

    /// Text the field starts with: the current value.
    private var prefillText: String {
        guard let value else { return "" }
        return ValueEditText.text(for: value.typedValue) ?? ""
    }

    var body: some View {
        Group {
            if !isPrepared {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    ProgressView().controlSize(.small)
                    Text("Loading type definition…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let plan = typedPlan {
                TypedWriteEditor(info: info, plan: plan, currentValue: currentValue ?? info.value,
                                 declaredTypeLabel: declaredTypeLabel)
                    .id("\(info.nodeId.toString())|\(plan.dataTypeId)|\(plan.valueRank)|\(plan.arrayDimensions ?? [])")
            } else {
                simpleEditor
            }
        }
        .task(id: info.nodeId) {
            if let dataType = info.dataType {
                await registry.prepare(dataType)
            }
            if let value {
                await registry.prepare(value.typedValue)
            }
            preparedNodeId = info.nodeId
            prefill()
        }
        // Keyed by node too: the next node can have the same shape.
        .onChange(of: liveMatrixShape.map { KeptShape(nodeId: info.nodeId, shape: $0) }, initial: true) { _, live in
            if let live { keptShape = live }
        }
        // A refreshed value replaces the prefill until the user edits.
        .onChange(of: prefillText) { _, _ in
            if !hasEdited { prefill() }
        }
        .confirmationDialog("Change the array length?", isPresented: $confirmResize) {
            Button("Write New Length", role: .destructive) { write(allowResize: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The input has a different number of elements than the current array. The array on the server gets the new length.")
        }
    }

    // Typed editor for structures, enumerations, arrays, OptionSets and a few
    // builtins the text field can't express; nil keeps the simple editor.
    private var typedPlan: TypedWritePlan? {
        guard let dataType = info.dataType else { return nil }
        let shape = isArray ? matrixShape : nil
        // A matrix edits with its own rank, so the grid editor appears.
        let rank: Int32 = shape.map { Int32($0.count) } ?? (isArray ? max(info.valueRank, 1) : -1)
        var editorType = dataType.toString()
        // Abstract declared type: edit as the value's concrete structure.
        if case .builtin(let type)? = registry.layout(for: editorType), type == 22 || type == 24,
           let concrete = concreteStructureType(value?.typedValue) {
            editorType = concrete
        }
        if !isArray, registry.optionSet(for: editorType) != nil {
            return TypedWritePlan(dataTypeId: editorType, valueRank: rank, arrayDimensions: shape)
        }
        switch registry.layout(for: editorType) {
        case .structure?, .enumeration?:
            return TypedWritePlan(dataTypeId: editorType, valueRank: rank, arrayDimensions: shape)
        case .builtin(let type)?:
            if isArray {
                // Abstract element types (ExtensionObject, DataValue,
                // DiagnosticInfo) keep the text input. Large arrays page.
                guard ![22, 23, 25].contains(type) else { return nil }
                return TypedWritePlan(dataTypeId: editorType, valueRank: rank, arrayDimensions: shape)
            }
            return [19, 20, 21].contains(type) ? TypedWritePlan(dataTypeId: editorType, valueRank: rank, arrayDimensions: shape) : nil
        case nil:
            return nil
        }
    }

    private func concreteStructureType(_ value: VariantValue?) -> String? {
        switch value?.resolved {
        case .structure(let s)?: return s.dataTypeId
        case .array(let items)?:
            if case .structure(let s)? = items.first { return s.dataTypeId }
            return nil
        default: return nil
        }
    }

    // Simple editor

    private var inputText: String {
        isBooleanScalar ? (boolValue ? "true" : "false") : newValue
    }

    private var validationMessage: String? {
        viewModel.attributeVM.validationMessage(for: inputText)
    }

    /// The input only differs from the array's length (it parses otherwise).
    private var isLengthChangeOnly: Bool {
        isArray && validationMessage != nil
            && viewModel.attributeVM.validationMessage(for: inputText, allowResize: true) == nil
    }

    private var simpleEditor: some View {
        let message = validationMessage
        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            Text("New Value")
                .font(.subheadline)
                .fontWeight(.semibold)

            if isBooleanScalar {
                Toggle(isOn: Binding(get: { boolValue }, set: { boolValue = $0; hasEdited = true })) {
                    Text(verbatim: boolValue ? "true" : "false")
                        .font(.body.monospaced())
                }
                .toggleStyle(.switch)
                .accessibilityLabel(Text("New Value for \(info.displayName)"))
            } else {
                TextField("New Value", text: Binding(get: { newValue }, set: { newValue = $0; hasEdited = true }),
                          axis: isArray ? .vertical : .horizontal)
                    .lineLimit(isArray ? 2...8 : 1...1)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
                    .labelsHidden()
                    .accessibilityLabel(Text("New Value for \(info.displayName)"))
            }

            if isArray {
                Text("Array: values separated by ; or new lines (commas when neither is used)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            if let message, !inputText.isEmpty || !isArray {
                Label(message, systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.statusError)
                    .fixedSize(horizontal: false, vertical: true)
                if isLengthChangeOnly {
                    Button("Write with New Length…") { confirmResize = true }
                        .controlSize(.small)
                }
            }

            if let lastWrite {
                writeReceipt(lastWrite)
            }

            ReadOnlyWriteNote()

            HStack {
                Text("Server DataType: \(declaredTypeLabel)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)

                Spacer()

                if hasEdited {
                    Button("Reset") {
                        hasEdited = false
                        prefill()
                    }
                    .controlSize(.small)
                    .help("Back to the current value")
                }

                Button {
                    write(allowResize: false)
                } label: {
                    if isWriting {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 16, height: 16)
                    } else {
                        Label("Write", systemImage: "square.and.arrow.up")
                    }
                }
                .buttonStyle(.borderedProminent)
                // Covers ⌘Return too: invalid input is never sent.
                .disabled(isWriting || message != nil || viewModel.isReadOnly)
                .keyboardShortcut(.return, modifiers: [.command])
                .help(viewModel.isReadOnly ? Text(verbatim: BrowserNodeActions.readOnlyNote) : Text("Write (⌘Return)"))
            }
        }
    }

    private func writeReceipt(_ receipt: WriteReceipt) -> some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Label("Written (Good) at \(receipt.date.formatted(date: .omitted, time: .standard))",
                  systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(Color.statusConnected)
            Spacer(minLength: 4)
            if receipt.previous != nil {
                Button("Restore Previous Value") { restorePrevious() }
                    .controlSize(.small)
                    .disabled(isWriting || viewModel.isReadOnly)
            }
        }
    }

    private func prefill() {
        newValue = prefillText
        if case .boolean(let flag)? = value?.typedValue { boolValue = flag }
    }

    private func write(allowResize: Bool) {
        let text = inputText
        let previous = value
        isWriting = true
        Task {
            // The input stays when the write fails, so it can be corrected.
            if await viewModel.attributeVM.writeValue(text, allowResize: allowResize) {
                hasEdited = false
                lastWrite = WriteReceipt(date: Date(), previous: previous)
                prefill()
            }
            isWriting = false
        }
    }

    /// Writes back the value that was current before the last write.
    private func restorePrevious() {
        guard let previous = lastWrite?.previous, viewModel.selectedNode?.nodeId == info.nodeId else { return }
        isWriting = true
        Task {
            do {
                try await viewModel.opcuaService.writeValue(previous, to: info.nodeId)
                lastWrite = nil
                hasEdited = false
                await viewModel.refreshCurrentValue()
            } catch {
                viewModel.presentError(OPCUAError.describe(error))
            }
            isWriting = false
        }
    }
}

struct TypedWritePlan {
    let dataTypeId: String
    let valueRank: Int32
    /// Matrix shape (nil for scalars and one-dimensional arrays); the
    /// element count then stays fixed and the write keeps the shape.
    var arrayDimensions: [Int32]? = nil
}

/// Form for structured, enumerated and array values, prefilled from the
/// current (decoded) value and written as a correctly typed variant.
private struct TypedWriteEditor: View {
    @Environment(MainViewModel.self) private var viewModel
    let info: OPCUANodeInfo
    let plan: TypedWritePlan
    let currentValue: OPCUADataValue?
    let declaredTypeLabel: String

    @State private var draft: VariantValue = .null
    @State private var hasDraft = false
    /// Draft text right after the last prefill; another text = user edits.
    @State private var prefilledDescription = ""
    @State private var isWriting = false
    @State private var startedFromDefaults = false
    @State private var hasUndecodedParts = false
    @State private var hasInvalidInput = false
    @State private var confirmDefaultsWrite = false
    @State private var encodingError: String?

    private var registry: CustomTypeRegistry { CustomTypeRegistry.shared }
    private var isUntouched: Bool { draft.description == prefilledDescription }

    var body: some View {
        let error = hasInvalidInput ? String(localized: "Correct the marked inputs first.") : encodingError
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack {
                Text("New Value")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Spacer()
                Button("Reset to Current Value", action: prefill)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }

            if startedFromDefaults {
                Label("The current value could not be decoded; the form starts with default values.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if hasUndecodedParts {
                Label("Parts of the value couldn't be decoded and are written unchanged.",
                      systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if hasDraft {
                VariantValueEditor(value: $draft, dataTypeId: plan.dataTypeId, valueRank: plan.valueRank,
                                   arrayDimensions: plan.arrayDimensions)
                    .environment(\.valueEditorLabel, info.displayName)
                    .onPreferenceChange(InvalidInputKey.self) { hasInvalidInput = $0 }
            }

            if let error {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.statusError)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ReadOnlyWriteNote()

            HStack {
                Text("Server DataType: \(declaredTypeLabel)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)

                Spacer()

                Button {
                    if startedFromDefaults { confirmDefaultsWrite = true } else { write() }
                } label: {
                    if isWriting {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 16, height: 16)
                    } else {
                        Label("Write", systemImage: "square.and.arrow.up")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!hasDraft || error != nil || isWriting || viewModel.isReadOnly)
                .keyboardShortcut(.return, modifiers: [.command])
                .help(viewModel.isReadOnly ? Text(verbatim: BrowserNodeActions.readOnlyNote) : Text("Write (⌘Return)"))
            }
        }
        .onAppear {
            if !hasDraft { prefill() }
        }
        // Field types resolved later, or the node's value arrived late:
        // refill while the user hasn't changed anything.
        .onChange(of: registry.revision) { _, _ in
            if startedFromDefaults && isUntouched { prefill() }
        }
        .onChange(of: currentValue?.value.typedValue.description) { _, _ in
            if isUntouched { prefill() }
        }
        // Encoding check off the body, debounced while typing.
        .task(id: draft.description) {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            encodingError = computeEncodingError()
        }
        .confirmationDialog("Write default values?", isPresented: $confirmDefaultsWrite) {
            Button("Write", role: .destructive, action: write)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The current value could not be decoded. Every field you didn't change is written with its default value.")
        }
    }

    private func computeEncodingError() -> String? {
        guard hasDraft else { return nil }
        if plan.valueRank < 1, case .structure? = registry.layout(for: plan.dataTypeId),
           !draft.isStructured {
            return String(localized: "The structure is not loaded yet.")
        }
        do {
            _ = try OPCUAVariant.typed(draft, dataTypeId: plan.dataTypeId, valueRank: plan.valueRank)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func prefill() {
        if let value = currentValue?.value.typedValue, !value.isNull {
            let display = value.displayValue(forDataType: plan.dataTypeId)
            startedFromDefaults = display.containsUndecoded
            hasUndecodedParts = !startedFromDefaults && display.containsUndecodedParts
            draft = startedFromDefaults
                ? registry.defaultValue(for: plan.dataTypeId, valueRank: plan.valueRank)
                : display
        } else {
            startedFromDefaults = false
            hasUndecodedParts = false
            draft = registry.defaultValue(for: plan.dataTypeId, valueRank: plan.valueRank)
        }
        // A matrix keeps its element count; without a current value it
        // starts with default elements in the declared shape.
        if let shape = plan.arrayDimensions, let count = MatrixShape.elementCount(shape), isEmptyArray(draft) {
            draft = .array(Array(repeating: registry.defaultValue(for: plan.dataTypeId), count: count))
        }
        prefilledDescription = draft.description
        hasDraft = true
        encodingError = computeEncodingError()
    }

    private func isEmptyArray(_ value: VariantValue) -> Bool {
        if case .array(let items) = value { return items.isEmpty }
        return value.isNull
    }

    private func write() {
        isWriting = true
        Task {
            let succeeded = await viewModel.attributeVM.writeTypedValue(
                draft, to: info.nodeId, dataTypeId: plan.dataTypeId, valueRank: plan.valueRank,
                arrayDimensions: plan.arrayDimensions?.compactMap { UInt32(exactly: $0) })
            if succeeded, let latest = viewModel.selectedNodeValue?.value.typedValue {
                let display = latest.displayValue(forDataType: plan.dataTypeId)
                if !display.containsUndecoded && !display.containsUndecodedParts {
                    draft = display
                    prefilledDescription = display.description
                    startedFromDefaults = false
                }
            }
            isWriting = false
        }
    }
}

/// Says why Write is off on a read-only connection.
private struct ReadOnlyWriteNote: View {
    @Environment(MainViewModel.self) private var viewModel

    var body: some View {
        if viewModel.isReadOnly {
            Label(BrowserNodeActions.readOnlyNote, systemImage: "lock")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
