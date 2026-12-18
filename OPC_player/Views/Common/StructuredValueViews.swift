//
//  StructuredValueViews.swift
//  OPC_player
//
//  Display and editing of structured, enumerated and array values
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit

extension EnvironmentValues {
    /// Name of the field/argument an editor edits, for VoiceOver.
    @Entry var valueEditorLabel: String? = nil
}

// Display

/// Read-only tree: structures and arrays expand into their fields/elements.
struct VariantValueTree: View {
    let value: VariantValue
    var name: String? = nil
    var typeName: String? = nil
    var initiallyExpanded = true
    /// Path of this node for "Copy Path" ("Recipe.Steps[3].Speed").
    var path = ""
    /// DataType of the value when known (OptionSet bit names).
    var dataTypeId: String? = nil
    /// Matrix shape of an array field.
    var arrayDimensions: [Int32]? = nil

    @State private var isExpanded: Bool?

    private var registry: CustomTypeRegistry { CustomTypeRegistry.shared }

    var body: some View {
        let resolved = value.resolved
        switch resolved {
        case .structure(let s):
            let definition = registry.definition(for: s.dataTypeId)
            DisclosureGroup(isExpanded: expandedBinding) {
                ForEach(s.fields) { field in
                    AnyView(VariantValueTree(
                        value: field.value, name: field.name, initiallyExpanded: false,
                        path: path.isEmpty ? field.name : "\(path).\(field.name)",
                        dataTypeId: definition?.fields.first { $0.name == field.name }?.dataTypeId,
                        arrayDimensions: field.arrayDimensions))
                }
            } label: {
                row(summary: s.fields.isEmpty ? String(localized: "(empty)") : "", type: s.typeName, value: resolved)
            }
        case .array(let items) where !items.isEmpty:
            DisclosureGroup(isExpanded: expandedBinding) {
                ForEach(Array(items.prefix(Self.maxElements).enumerated()), id: \.offset) { index, item in
                    AnyView(VariantValueTree(value: item, name: "[\(index)]", initiallyExpanded: false,
                                             path: "\(path)[\(index)]", dataTypeId: dataTypeId))
                }
                if items.count > Self.maxElements {
                    Text("\(items.count - Self.maxElements) more elements")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } label: {
                row(summary: items.count <= 8 ? summary(resolved) : "", type: arrayLabel(items.count), value: resolved)
            }
        default:
            row(summary: summary(resolved), type: typeName ?? resolved.typeLabel, value: resolved)
        }
    }

    private static let maxElements = 500

    private var expandedBinding: Binding<Bool> {
        Binding(get: { isExpanded ?? initiallyExpanded }, set: { isExpanded = $0 })
    }

    private func arrayLabel(_ count: Int) -> String {
        if let dims = arrayDimensions, dims.count > 1 {
            return String(localized: "Matrix [\(dims.map(String.init).joined(separator: "×"))]")
        }
        return String(localized: "Array [\(count)]")
    }

    private func summary(_ value: VariantValue) -> String {
        if let dataTypeId, let optionSet = registry.optionSet(for: dataTypeId), let raw = value.unsignedBits {
            return optionSet.optionSetDescription(raw)
        }
        switch value {
        case .extensionObject(let eo): return eo.description
        case .array(let items): return "[" + items.map(summary).joined(separator: ", ") + "]"
        default: return value.description
        }
    }

    private func row(summary: String, type: String?, value: VariantValue) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.sm) {
            if let name {
                Text(verbatim: name)
                    .font(.callout.weight(.medium))
            }
            Text(verbatim: summary)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .lineLimit(3)
            if case .extensionObject(let eo) = value, let failure = registry.decodeFailure(for: eo.encodingId) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .help(failure)
                    .accessibilityLabel(Text("Not decoded: \(failure)"))
            }
            Spacer(minLength: DesignTokens.Spacing.sm)
            if let type, !type.isEmpty {
                Text(verbatim: type)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .contextMenu {
            Button("Copy Value") { ValueClipboard.copy(summary.isEmpty ? value.description : summary) }
            if !path.isEmpty {
                Button("Copy Path") { ValueClipboard.copy(path) }
            }
            Button("Copy as JSON") { ValueClipboard.copy(ValueClipboard.json(value)) }
        }
    }
}

/// One-line value; structured values add a button that shows the tree.
struct StructuredValueLabel: View {
    let value: VariantValue
    var font: Font = .body.monospaced()
    var lineLimit = 1

    @State private var showDetails = false

    var body: some View {
        // Resolve once per render; decoding is cached by the registry.
        let resolved = value.resolved
        HStack(spacing: DesignTokens.Spacing.xs) {
            Text(verbatim: resolved.displayText)
                .font(font)
                .lineLimit(lineLimit)
                .truncationMode(.tail)
            if case .extensionObject(let eo) = resolved,
               let failure = CustomTypeRegistry.shared.decodeFailure(for: eo.encodingId) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .help(failure)
                    .accessibilityLabel(Text("Not decoded: \(failure)"))
            }
            if resolved.hasChildren {
                Button {
                    showDetails = true
                } label: {
                    Image(systemName: "list.bullet.indent")
                }
                .buttonStyle(.borderless)
                .help("Show fields")
                .accessibilityLabel(Text("Show fields"))
                .popover(isPresented: $showDetails) {
                    ScrollView {
                        VariantValueTree(value: value)
                            .padding()
                    }
                    .frame(minWidth: 320, idealWidth: 420, minHeight: 120, idealHeight: 320)
                }
            }
        }
    }
}

/// Clipboard helpers for value rows.
enum ValueClipboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        ToastManager.shared.success(String(localized: "toast.copied"),
                                    message: String(localized: "toast.copied.message"))
    }

    /// JSON of a value (structures as objects, same form as event export).
    static func json(_ value: VariantValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        guard let data = try? encoder.encode(EventFieldFormatter.jsonValue(value)) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }
}

extension VariantValue {
    /// Structures and non-empty arrays expand in the tree views.
    var hasChildren: Bool {
        switch self {
        case .structure: return true
        case .array(let items): return !items.isEmpty
        default: return false
        }
    }

    /// Text without decoding raw bodies again (they are already resolved).
    var displayText: String {
        if case .extensionObject(let eo) = self { return eo.description }
        return description
    }

    /// Short type name for display rows.
    var typeLabel: String {
        switch self {
        case .structure(let s): return s.typeName
        case .enumeration: return String(localized: "Enumeration")
        case .extensionObject: return "ExtensionObject"
        case .null: return ""
        default: return inferredBuiltinType.displayName
        }
    }

    /// Bits of an unsigned (OptionSet) value.
    var unsignedBits: UInt64? {
        switch self {
        case .byte(let v): return UInt64(v)
        case .uint16(let v): return UInt64(v)
        case .uint32(let v): return UInt64(v)
        case .uint64(let v): return v
        case .sbyte(let v): return UInt64(UInt8(bitPattern: v))
        case .int16(let v): return UInt64(UInt16(bitPattern: v))
        case .int32(let v): return UInt64(UInt32(bitPattern: v))
        case .int64(let v): return UInt64(bitPattern: v)
        default: return nil
        }
    }
}

// Typed variants for sending

extension OPCUAVariant {
    /// Variant for a value edited against a DataType (method input, write).
    /// Structures are encoded here so encoding errors surface to the caller.
    /// `arrayDimensions` (ValueRank >= 2) keeps a matrix shape; ignored when
    /// it doesn't match the element count.
    static func typed(_ value: VariantValue, dataTypeId: String, valueRank: Int32,
                      arrayDimensions: [UInt32] = []) throws -> OPCUAVariant {
        let registry = CustomTypeRegistry.shared
        func encoded(_ v: VariantValue) throws -> VariantValue {
            if case .structure(let s) = v { return .extensionObject(try registry.encodeThrowing(s)) }
            return v
        }
        // The bridge sends NodeIds without URI or server index; refuse
        // instead of silently writing a different node.
        let topLevel: [VariantValue] = if case .array(let a) = value { a } else { [value] }
        if let expanded = topLevel.first(where: { $0.variantTypeCode == 18 }) {
            throw OPCUABinaryError.invalid(String(localized: "\(expanded.plainText) is an ExpandedNodeId with a namespace URI or server index. Only values inside structures can be sent in this form; use ns=<index> instead."))
        }
        let elementType: OPCUABuiltinType
        switch registry.layout(for: dataTypeId) {
        case .builtin(let t)?: elementType = OPCUABuiltinType(rawValue: Int(t)) ?? .variant
        case .enumeration?: elementType = .int32
        case .structure?: elementType = .extensionObject
        case nil: elementType = value.inferredBuiltinType
        }
        // ValueRank 0 = one or more dimensions, i.e. an array as well.
        if valueRank >= 0 {
            let items: [VariantValue]
            if case .array(let a) = value { items = a } else { items = value.isNull ? [] : [value] }
            return OPCUAVariant(typedValue: .array(try items.map(encoded)), type: elementType, isArray: true)
                .shaped(arrayDimensions)
        }
        return OPCUAVariant(typedValue: try encoded(value), type: elementType)
    }

    /// The same array with a matrix shape, so a write keeps rows and columns
    /// instead of sending a flat array. Unchanged for scalars, for fewer than
    /// two dimensions and when the shape doesn't hold every element.
    func shaped(_ dimensions: [UInt32]) -> OPCUAVariant {
        guard isArray, dimensions.count > 1, case .array(let items) = typedValue,
              dimensions.reduce(1, { $0 * Int($1) }) == items.count else { return self }
        var copy = OPCUAVariant(typedValue: typedValue, type: builtinType, isArray: true, arrayDimensions: dimensions)
        copy.locale = locale
        return copy
    }
}

// Editing

/// Editor for a value of any DataType: builtin fields, enum pickers,
/// OptionSet checkboxes, nested structures, unions, optional fields and arrays.
struct VariantValueEditor: View {
    @Binding var value: VariantValue
    let dataTypeId: String
    var valueRank: Int32 = -1
    var depth = 0
    /// Matrix shape (ValueRank > 1); the element count then stays fixed.
    var arrayDimensions: [Int32]? = nil

    private var registry: CustomTypeRegistry { CustomTypeRegistry.shared }

    var body: some View {
        Group {
            if valueRank >= 0 {
                ArrayValueEditor(value: $value, dataTypeId: dataTypeId, depth: depth,
                                 fixedShape: valueRank > 1 ? arrayDimensions : nil)
            } else {
                switch registry.layout(for: dataTypeId) {
                case .builtin(let type)?:
                    if let optionSet = registry.optionSet(for: dataTypeId) {
                        OptionSetEditor(value: $value, definition: optionSet, builtinType: type)
                    } else {
                        BuiltinValueEditor(value: $value, builtinType: type, dataTypeId: dataTypeId, depth: depth)
                    }
                case .enumeration(let id)?:
                    EnumValueEditor(value: $value, definition: registry.definition(for: id))
                case .structure(let id)?:
                    structureEditor(id)
                case nil:
                    resolving
                }
            }
        }
        .task(id: taskKey) {
            if registry.layout(for: dataTypeId) == nil || needsDependencies {
                await registry.resolve(dataTypeId)
            }
            // The concrete type of a raw or subtyped value.
            switch value {
            case .extensionObject: await registry.prepare(value)
            case .structure(let s) where registry.definition(for: s.dataTypeId) == nil:
                await registry.resolve(s.dataTypeId)
            default: break
            }
        }
    }

    private var taskKey: String {
        switch value {
        case .extensionObject(let eo): return "\(dataTypeId)|\(eo.encodingId)"
        case .structure(let s): return "\(dataTypeId)|\(s.dataTypeId)"
        default: return dataTypeId
        }
    }

    @ViewBuilder
    private func structureEditor(_ id: String) -> some View {
        if let declared = registry.definition(for: id) {
            switch value {
            case .extensionObject(let eo) where registry.decode(eo) == nil:
                // Never replaced silently: shown raw and written unchanged.
                RawStructureEditor(value: $value, encoding: eo, defaultTypeId: declared.dataTypeId)
            case .structure(let s) where s.dataTypeId != declared.dataTypeId && registry.definition(for: s.dataTypeId) == nil:
                resolving
            default:
                StructureValueEditor(value: $value,
                                     definition: registry.editingDefinition(declared: declared, value: value),
                                     declared: declared, depth: depth)
            }
        } else {
            resolving
        }
    }

    private var needsDependencies: Bool {
        guard case .structure(let id)? = registry.layout(for: dataTypeId) else { return false }
        return registry.definition(for: id) == nil
    }

    private var resolving: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            ProgressView().controlSize(.small)
            Text("Loading type definition…")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Structure that can't be decoded: kept as is unless the user replaces it.
private struct RawStructureEditor: View {
    @Binding var value: VariantValue
    let encoding: ExtensionObjectValue
    let defaultTypeId: String

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text(verbatim: encoding.description)
                .font(.callout.monospaced())
            Text("This value can't be decoded and is written unchanged.")
                .font(.caption)
                .foregroundStyle(.orange)
            if let failure = CustomTypeRegistry.shared.decodeFailure(for: encoding.encodingId) {
                Text(verbatim: failure)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Button("Replace with Default Values") {
                value = CustomTypeRegistry.shared.defaultValue(for: defaultTypeId)
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
        }
        .accessibilityElement(children: .contain)
    }
}

private struct BuiltinValueEditor: View {
    @Binding var value: VariantValue
    let builtinType: UInt8
    var dataTypeId: String? = nil
    var depth = 0

    @Environment(\.valueEditorLabel) private var label

    var body: some View {
        switch builtinType {
        case 1:
            Toggle(isOn: Binding(get: { value.coercedBool }, set: { value = .boolean($0) })) {
                Text(value.coercedBool ? "True" : "False")
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .accessibilityLabel(Text(verbatim: label ?? String(localized: "Value")))
        case 13:
            DateTimeValueEditor(value: $value)
        case 24:
            VariantTypedEditor(value: $value, dataTypeId: dataTypeId ?? "i=24", depth: depth)
        case 22:
            if case .structure(let s) = value, let def = CustomTypeRegistry.shared.definition(for: s.dataTypeId) {
                StructureValueEditor(value: $value, definition: def, depth: depth)
            } else {
                Text("This field holds an abstract structure and can't be edited here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case 23:
            Text("DataValue fields can't be edited here.")
                .font(.caption)
                .foregroundStyle(.secondary)
        case 25:
            Text("DiagnosticInfo fields can't be edited here.")
                .font(.caption)
                .foregroundStyle(.secondary)
        default:
            ParsedTextField(value: $value, builtinType: builtinType)
        }
    }
}

/// DateTime with seconds and milliseconds. 0 ticks (MinDateTime) is the
/// wire's "no time" and shows as (null); MaxDateTime stays a marker.
private struct DateTimeValueEditor: View {
    @Binding var value: VariantValue

    @Environment(\.valueEditorLabel) private var label

    private var date: Date? {
        if case .dateTime(let d) = value { return d }
        return nil
    }

    private var isNull: Bool { date.map(OPCUADateTime.isMin) ?? true }

    /// Seconds within the minute incl. milliseconds (the macOS picker stops
    /// at minutes).
    private var seconds: Double {
        guard let date else { return 0 }
        let ms = Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
        return Double(((ms % 60_000) + 60_000) % 60_000) / 1000
    }

    private static func minuteStart(_ date: Date) -> TimeInterval {
        (date.timeIntervalSince1970 / 60).rounded(.down) * 60
    }

    private var accessibilityName: String { label ?? String(localized: "Value") }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if isNull {
                Text(verbatim: "(null)")
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text("\(accessibilityName): no time set"))
                Button("Set Time") { value = .dateTime(Self.wholeMilliseconds(Date())) }
                    .controlSize(.small)
            } else {
                DatePicker("Value", selection: Binding(
                    get: { min(max(date ?? Date(), OPCUADateTime.minDate), OPCUADateTime.maxDate) },
                    set: { picked in
                        // Minutes come from the picker, seconds and ms from the field.
                        value = .dateTime(Date(timeIntervalSince1970: Self.minuteStart(picked) + seconds))
                    }),
                    in: OPCUADateTime.minDate...OPCUADateTime.maxDate,
                    displayedComponents: [.date, .hourAndMinute])
                .labelsHidden()
                .accessibilityLabel(Text(verbatim: accessibilityName))
                TextField("s", value: Binding(
                    get: { seconds },
                    set: { newValue in
                        guard let date, newValue.isFinite else { return }
                        let clamped = min(max(newValue, 0), 59.999)
                        let ms = (clamped * 1000).rounded() / 1000
                        value = .dateTime(Date(timeIntervalSince1970: Self.minuteStart(date) + ms))
                    }), format: .number.precision(.fractionLength(3)).grouping(.never))
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospacedDigit())
                    .frame(width: 64)
                    .help("Seconds with milliseconds (0–59.999)")
                    .accessibilityLabel(Text("\(accessibilityName), seconds"))
                if let date, OPCUADateTime.isMax(date) {
                    Text(verbatim: "MaxDateTime").font(.caption).foregroundStyle(.secondary)
                }
            }
            Menu {
                Button("Now") { value = .dateTime(Self.wholeMilliseconds(Date())) }
                Button("No Time (null)") { value = .dateTime(OPCUADateTime.minDate) }
                Button { value = .dateTime(OPCUADateTime.maxDate) } label: { Text(verbatim: "MaxDateTime") }
                if let date, !isNull {
                    Divider()
                    Button("Copy as ISO 8601") { ValueClipboard.copy(date.formatted(OPCDateFormat.persist)) }
                }
            } label: {
                Image(systemName: "clock.arrow.circlepath")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel(Text("\(accessibilityName), time options"))
        }
    }

    /// OPC UA keeps 100 ns ticks; the editor works in whole milliseconds.
    private static func wholeMilliseconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded(.down) / 1000)
    }
}

/// True while any typed input field below holds text that doesn't parse;
/// forms disable Write/Call so a stale last-valid value is never sent.
struct InvalidInputKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// Text input that only commits values that parse for the builtin type.
private struct ParsedTextField: View {
    @Binding var value: VariantValue
    let builtinType: UInt8

    @Environment(\.valueEditorLabel) private var label
    @State private var text = ""
    @State private var error: String?
    /// Text set from the value (not typed): shown, but never committed back,
    /// so opening a form can't change a value's type.
    @State private var programmaticText: String?

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.roundedBorder)
            .font(.body.monospaced())
            .overlay(alignment: .trailing) {
                if let error {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                        .padding(.trailing, DesignTokens.Spacing.xs)
                        .help(error)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel(Text(verbatim: label ?? placeholder))
            .accessibilityHint(error.map { Text(verbatim: $0) } ?? Text(verbatim: ""))
            .preference(key: InvalidInputKey.self, value: error != nil)
            .onAppear {
                show(Self.text(for: value))
            }
            .onChange(of: value.description) { _, newDescription in
                // External change (e.g. reset): show it unless the text already means it.
                if (try? OPCUAValueParser.parse(text, builtinType: builtinType))?.description != newDescription {
                    show(Self.text(for: value))
                }
            }
            .onChange(of: text) { _, newText in
                do {
                    let parsed = try OPCUAValueParser.parse(newText, builtinType: builtinType)
                    error = nil
                    if newText != programmaticText, parsed.description != value.description { value = parsed }
                } catch let failure {
                    // Empty numeric text doesn't parse either and counts as invalid.
                    error = failure.localizedDescription
                }
                if newText != programmaticText { programmaticText = nil }
            }
            .onChange(of: error != nil) { _, isInvalid in
                // Announce the change from valid to invalid once, not per keystroke.
                if isInvalid, let error {
                    AccessibilityNotification.Announcement(error).post()
                }
            }
    }

    private func show(_ newText: String) {
        programmaticText = newText
        text = newText
        do {
            _ = try OPCUAValueParser.parse(newText, builtinType: builtinType)
            error = nil
        } catch let failure {
            error = failure.localizedDescription
        }
    }

    private var placeholder: String {
        switch builtinType {
        case 2...9: return String(localized: "Integer (0x…, 0b… allowed)")
        case 10, 11: return String(localized: "Decimal")
        case 14: return "00000000-0000-0000-0000-000000000000"
        case 15: return String(localized: "Base64 or 0x…")
        case 17: return "ns=1;s=Name"
        case 18: return "nsu=urn:…;s=Name"
        case 19: return "0x00000000"
        default: return String(localized: "Text")
        }
    }

    static func text(for value: VariantValue) -> String {
        switch value {
        case .byteString(let d): return d.base64EncodedString()
        case .statusCode(let c): return String(format: "0x%08X", c)
        case .enumeration(let e): return String(e.value)
        default: return value.plainText
        }
    }
}

/// BaseDataType / Number / Integer / UInteger field: the user picks the
/// concrete type; the current type is always kept selectable.
private struct VariantTypedEditor: View {
    @Binding var value: VariantValue
    let dataTypeId: String
    let depth: Int

    @Environment(\.valueEditorLabel) private var label
    @State private var emptyArrayType: UInt8 = 6
    /// ExpandedNodeId picked for text without URI/server index: both are
    /// stored as NodeId text, so remember the choice to keep the picker stable.
    @State private var prefersExpanded = false

    /// 0 stands for a null Variant.
    private static let nullChoice: UInt8 = 0
    private static let scalarTypes: [UInt8] = Array(1...15) + Array(17...21)

    private var allowed: [UInt8] {
        switch dataTypeId {
        case "i=26": return Array(2...11)
        case "i=27": return [2, 4, 6, 8]
        case "i=28": return [3, 5, 7, 9]
        default: return Self.scalarTypes
        }
    }

    private var currentType: UInt8 {
        if value.isNull { return Self.nullChoice }
        if case .enumeration = value { return 6 }
        let code = value.variantTypeCode
        if code == 17, prefersExpanded { return 18 }
        return code
    }

    private var choices: [UInt8] {
        var result = [Self.nullChoice] + allowed
        if (1...21).contains(currentType), !result.contains(currentType) { result.append(currentType) }
        return result
    }

    var body: some View {
        switch value {
        case .structure(let s):
            nonScalar {
                if let def = CustomTypeRegistry.shared.definition(for: s.dataTypeId) {
                    StructureValueEditor(value: $value, definition: def, depth: depth + 1)
                } else {
                    Text(verbatim: s.description).font(.callout.monospaced())
                }
            }
        case .extensionObject(let eo):
            nonScalar {
                Text(verbatim: eo.description).font(.callout.monospaced())
                Text("This value can't be decoded and is written unchanged.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        case .array(let items):
            nonScalar {
                let elementType = items.isEmpty ? emptyArrayType : value.variantTypeCode
                if items.isEmpty {
                    Picker("Element type", selection: $emptyArrayType) {
                        ForEach(Self.scalarTypes, id: \.self) { type in
                            Text(verbatim: Self.name(type)).tag(type)
                        }
                    }
                    .fixedSize()
                }
                ArrayValueEditor(value: $value, dataTypeId: "i=\(elementType)", depth: depth + 1)
            }
        default:
            HStack(spacing: DesignTokens.Spacing.sm) {
                Picker("Type", selection: Binding(get: { currentType }, set: change(to:))) {
                    ForEach(choices, id: \.self) { type in
                        Text(verbatim: Self.name(type)).tag(type)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel(Text("\(label ?? String(localized: "Value")) type"))
                if currentType != Self.nullChoice {
                    BuiltinValueEditor(value: $value, builtinType: currentType)
                }
            }
        }
    }

    /// Structures, raw values and arrays: edited in place, or replaced by a scalar.
    private func nonScalar<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            content()
            Button("Replace with Scalar") { value = CustomTypeRegistry.defaultBuiltin(allowed.first ?? 6) }
                .buttonStyle(.borderless)
                .controlSize(.small)
        }
    }

    /// Keeps what the text means in the new type; the type's default otherwise.
    private func change(to type: UInt8) {
        prefersExpanded = type == 18
        guard type != Self.nullChoice else { value = .null; return }
        if let converted = try? OPCUAValueParser.parse(ParsedTextField.text(for: value), builtinType: type),
           !value.isNull {
            value = converted
        } else {
            value = CustomTypeRegistry.defaultBuiltin(type)
        }
    }

    private static func name(_ type: UInt8) -> String {
        if type == nullChoice { return String(localized: "Null") }
        // OPCUABuiltinType has no ExpandedNodeId case.
        if type == 18 { return "ExpandedNodeId" }
        return OPCUABuiltinType(rawValue: Int(type))?.displayName ?? "\(type)"
    }
}

/// Checkbox per named bit; undeclared bits and the unsigned type are kept.
private struct OptionSetEditor: View {
    @Binding var value: VariantValue
    let definition: CustomDataTypeDefinition
    let builtinType: UInt8

    @Environment(\.valueEditorLabel) private var label

    private var width: Int {
        switch builtinType {
        case 3: return 8
        case 5: return 16
        case 7: return 32
        default: return 64
        }
    }

    private var raw: UInt64 { value.unsignedBits ?? 0 }

    private var bits: [CustomDataTypeDefinition.EnumField] {
        definition.enumFields.filter { $0.value >= 0 && $0.value < Int64(width) }.sorted { $0.value < $1.value }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
            ForEach(bits) { field in
                let mask = UInt64(1) << UInt64(field.value)
                Toggle(isOn: Binding(
                    get: { raw & mask != 0 },
                    set: { on in set(on ? raw | mask : raw & ~mask) })) {
                    Text(verbatim: field.displayName.isEmpty ? field.name : field.displayName)
                }
                .toggleStyle(.checkbox)
                .controlSize(.small)
            }
            Text(verbatim: definition.optionSetDescription(raw))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: label ?? definition.name))
    }

    private func set(_ newRaw: UInt64) {
        switch builtinType {
        case 3: value = .byte(UInt8(truncatingIfNeeded: newRaw))
        case 5: value = .uint16(UInt16(truncatingIfNeeded: newRaw))
        case 7: value = .uint32(UInt32(truncatingIfNeeded: newRaw))
        default: value = .uint64(newRaw)
        }
    }
}

private struct EnumValueEditor: View {
    @Binding var value: VariantValue
    let definition: CustomDataTypeDefinition?

    @Environment(\.valueEditorLabel) private var label

    private var current: Int32 {
        switch value {
        case .enumeration(let e): return e.value
        default: return Int32(clamping: (try? value.coercedInteger()) ?? 0)
        }
    }

    var body: some View {
        if let definition, !definition.enumFields.isEmpty {
            Picker("Value", selection: Binding(
                get: { current },
                set: { new in value = .enumeration(EnumerationValue(value: new, name: definition.enumName(for: new))) })) {
                ForEach(definition.enumFields) { field in
                    Text(verbatim: "\(field.displayName.isEmpty ? field.name : field.displayName) (\(field.value))")
                        .tag(Int32(clamping: field.value))
                }
                // A value the definition doesn't list stays selectable.
                if !definition.enumFields.contains(where: { $0.value == Int64(current) }) {
                    Text(verbatim: "\(current)").tag(current)
                }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel(Text(verbatim: label ?? definition.name))
        } else {
            ParsedTextField(value: $value, builtinType: 6)
        }
    }
}

private struct StructureValueEditor: View {
    @Binding var value: VariantValue
    /// Definition the value is edited with (a subtype when the value is one).
    let definition: CustomDataTypeDefinition
    /// Declared type of the field, when it differs from `definition`.
    var declared: CustomDataTypeDefinition? = nil
    let depth: Int

    private var registry: CustomTypeRegistry { CustomTypeRegistry.shared }

    private var structure: StructureValue {
        if let s = value.structureValue, s.dataTypeId == definition.dataTypeId { return s }
        if case .structure(let s) = registry.defaultValue(for: definition.dataTypeId) { return s }
        return StructureValue(dataTypeId: definition.dataTypeId, typeName: definition.name, fields: [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            if let declared, declared.dataTypeId != definition.dataTypeId {
                Text("\(definition.name) (subtype of \(declared.name))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if definition.isUnion {
                unionPicker
            }
            ForEach(visibleFields) { field in
                fieldRow(field)
            }
        }
        .padding(.leading, depth > 0 ? DesignTokens.Spacing.md : 0)
        .overlay(alignment: .leading) {
            if depth > 0 {
                Rectangle().fill(.quaternary).frame(width: 2)
            }
        }
        .onAppear {
            // Only an empty value starts from defaults; anything else is kept.
            if value.isNull { value = .structure(structure) }
        }
    }

    private var visibleFields: [CustomDataTypeDefinition.Field] {
        guard definition.isUnion else { return definition.fields }
        let selected = structure.fields.first?.name
        return definition.fields.filter { $0.name == selected }
    }

    private var unionPicker: some View {
        Picker("Variant", selection: Binding(
            get: { structure.fields.first?.name ?? "" },
            set: { name in
                var s = structure
                // "None" is the null union (selector 0).
                guard !name.isEmpty, let field = definition.fields.first(where: { $0.name == name }) else {
                    s.fields = []
                    value = .structure(s)
                    return
                }
                s.fields = [registryDefaultField(field)]
                value = .structure(s)
            })) {
            Text("None").tag("")
            ForEach(definition.fields) { field in
                Text(verbatim: field.name).tag(field.name)
            }
        }
        .fixedSize()
        .accessibilityLabel(Text("\(definition.name) variant"))
    }

    private func registryDefaultField(_ field: CustomDataTypeDefinition.Field) -> StructureFieldValue {
        if case .structure(let s) = registry.defaultValue(for: definition.dataTypeId),
           let matching = s.fieldValue(named: field.name) {
            return matching
        }
        return StructureFieldValue(name: field.name,
                                   value: registry.defaultValue(for: field.dataTypeId, valueRank: field.valueRank))
    }

    @ViewBuilder
    private func fieldRow(_ field: CustomDataTypeDefinition.Field) -> some View {
        let current = structure.fieldValue(named: field.name)
        let isSet = !(current?.value.isNull ?? true) || !field.isOptional || definition.isUnion
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text(verbatim: field.name)
                    .font(.callout.weight(.medium))
                Text(verbatim: typeLabel(field, dimensions: current?.arrayDimensions))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if field.isOptional && !definition.isUnion {
                    Spacer()
                    Toggle("Set", isOn: Binding(
                        get: { isSet },
                        set: { on in
                            if on {
                                let fresh = registryDefaultFieldForOptional(field)
                                update(field.name, fresh.value, dimensions: fresh.arrayDimensions)
                            } else {
                                update(field.name, .null)
                            }
                        }))
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .accessibilityLabel(Text("Set \(field.name)"))
                }
            }
            if !field.description.isEmpty {
                Text(verbatim: field.description)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if isSet {
                AnyView(VariantValueEditor(
                    value: Binding(
                        get: { structure[field: field.name] ?? .null },
                        set: { update(field.name, $0) }),
                    dataTypeId: field.dataTypeId,
                    valueRank: field.valueRank,
                    depth: depth + 1,
                    arrayDimensions: current?.arrayDimensions)
                    .environment(\.valueEditorLabel, field.name))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "\(field.name), \(typeLabel(field, dimensions: current?.arrayDimensions))"))
    }

    private func registryDefaultFieldForOptional(_ field: CustomDataTypeDefinition.Field) -> StructureFieldValue {
        guard field.valueRank > 1 else {
            return StructureFieldValue(name: field.name,
                                       value: registry.defaultValue(for: field.dataTypeId, valueRank: field.valueRank))
        }
        return registryDefaultField(field)
    }

    private func typeLabel(_ field: CustomDataTypeDefinition.Field, dimensions: [Int32]?) -> String {
        let name = registry.typeName(for: field.dataTypeId) ?? field.dataTypeId
        if field.valueRank > 1 {
            let shape = dimensions ?? field.arrayDimensions.compactMap { Int32(exactly: $0) }
            return shape.isEmpty ? "\(name)[,]" : "\(name)[\(shape.map(String.init).joined(separator: "×"))]"
        }
        return field.valueRank >= 1 ? "\(name)[]" : name
    }

    /// Replaces one field; its matrix shape is kept unless a new one is given.
    private func update(_ name: String, _ newValue: VariantValue, dimensions: [Int32]? = nil) {
        var s = structure
        if let index = s.fields.firstIndex(where: { $0.name == name }) {
            s.fields[index].value = newValue
            if let dimensions { s.fields[index].arrayDimensions = dimensions }
        } else {
            s.fields.append(StructureFieldValue(name: name, value: newValue, arrayDimensions: dimensions))
        }
        value = .structure(s)
    }
}

/// Array editor with paging (large arrays stay responsive), bulk paste,
/// duplicate/move/remove and a fixed element count for matrices.
private struct ArrayValueEditor: View {
    @Binding var value: VariantValue
    let dataTypeId: String
    let depth: Int
    /// Matrix shape: elements can be edited but not added or removed.
    var fixedShape: [Int32]? = nil

    @Environment(\.valueEditorLabel) private var label
    @State private var page = 0
    @State private var invalidOnPage = false
    @State private var showPaste = false
    @State private var pasteText = ""
    @State private var confirmClear = false
    @State private var showsGrid = true

    static let pageSize = 50

    private var registry: CustomTypeRegistry { CustomTypeRegistry.shared }

    private var items: [VariantValue] {
        if case .array(let a) = value { return a }
        return value.isNull ? [] : [value]
    }

    private var pageCount: Int { max(1, (items.count + Self.pageSize - 1) / Self.pageSize) }
    private var currentPage: Int { min(page, pageCount - 1) }
    private var pageRange: Range<Int> {
        let start = currentPage * Self.pageSize
        return start..<min(start + Self.pageSize, items.count)
    }

    private var isFixed: Bool { fixedShape != nil }

    /// Rows and columns of a 2-D matrix of simple values that fits a grid
    /// (row-major: element [r][c] is at r * columns + c).
    private var gridShape: (rows: Int, columns: Int)? {
        guard let shape = fixedShape, shape.count == 2, elementBuiltinType != nil,
              shape[0] > 0, shape[1] > 0 else { return nil }
        let rows = Int(shape[0]), columns = Int(shape[1])
        guard rows * columns == items.count, items.count <= 400, columns <= 16 else { return nil }
        return (rows, columns)
    }

    private var elementBuiltinType: UInt8? {
        guard case .builtin(let type)? = registry.layout(for: dataTypeId), (1...21).contains(type) else { return nil }
        return type
    }

    private var isStructured: Bool {
        if case .structure? = registry.layout(for: dataTypeId) { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            header
            if let grid = gridShape, showsGrid {
                matrixGrid(grid)
            } else {
                ForEach(Array(pageRange), id: \.self) { index in
                    elementRow(index)
                }
            }
            if !isFixed {
                Button {
                    value = .array(items + [registry.defaultValue(for: dataTypeId)])
                    page = pageCount - 1
                } label: {
                    Label("Add Element", systemImage: "plus.circle")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }
        }
        .onPreferenceChange(InvalidInputKey.self) { invalidOnPage = $0 }
        .sheet(isPresented: $showPaste) { pasteSheet }
        .confirmationDialog("Remove all elements?", isPresented: $confirmClear) {
            Button("Remove All", role: .destructive) { value = .array([]); page = 0 }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var header: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if let shape = fixedShape, shape.count > 1 {
                Text("Matrix \(shape.map(String.init).joined(separator: "×")), \(items.count) elements")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("\(items.count) elements")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if pageCount > 1, !(gridShape != nil && showsGrid) {
                Button {
                    page = currentPage - 1
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(currentPage == 0 || invalidOnPage)
                .accessibilityLabel(Text("Previous page"))
                Text("Page \(currentPage + 1) of \(pageCount)")
                    .font(.caption.monospacedDigit())
                Button {
                    page = currentPage + 1
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(currentPage >= pageCount - 1 || invalidOnPage)
                .accessibilityLabel(Text("Next page"))
                if invalidOnPage {
                    Text("Correct the marked inputs to change pages.")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            Menu {
                if elementBuiltinType != nil {
                    Button("Paste Values…") {
                        pasteText = ""
                        showPaste = true
                    }
                }
                Button("Copy as JSON") { ValueClipboard.copy(ValueClipboard.json(value)) }
                if gridShape != nil {
                    Button(showsGrid ? String(localized: "Show as List") : String(localized: "Show as Grid")) {
                        showsGrid.toggle()
                    }
                }
                if !isFixed {
                    Divider()
                    Button("Remove All Elements", role: .destructive) { confirmClear = true }
                        .disabled(items.isEmpty)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel(Text("Array actions"))
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
    }

    @ViewBuilder
    private func elementRow(_ index: Int) -> some View {
        let elementLabel = "\(label ?? "") [\(index)]".trimmingCharacters(in: .whitespaces)
        let editor = AnyView(VariantValueEditor(
            value: Binding(
                get: { index < items.count ? items[index] : .null },
                set: { new in
                    var a = items
                    guard index < a.count else { return }
                    a[index] = new
                    value = .array(a)
                }),
            dataTypeId: dataTypeId, valueRank: -1, depth: depth + 1)
            .environment(\.valueEditorLabel, elementLabel))
        Group {
            if isStructured && items.count > 10 {
                // Collapsed by default so a long structure array stays light.
                DisclosureGroup {
                    editor
                } label: {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        indexLabel(index)
                        Text(verbatim: items[index].resolved.displayText)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                    indexLabel(index)
                    editor
                    if !isFixed {
                        Button {
                            remove(index)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("Remove element")
                        .accessibilityLabel(Text("Remove element \(index)"))
                    }
                }
            }
        }
        .contextMenu {
            Button("Move Up") { move(index, by: -1) }.disabled(index == 0)
            Button("Move Down") { move(index, by: 1) }.disabled(index >= items.count - 1)
            if !isFixed {
                Button("Duplicate") { duplicate(index) }
                Button("Remove", role: .destructive) { remove(index) }
            }
        }
    }

    /// Matrix as rows and columns; scrolls sideways in narrow windows.
    private func matrixGrid(_ shape: (rows: Int, columns: Int)) -> some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: DesignTokens.Spacing.xs,
                 verticalSpacing: DesignTokens.Spacing.xs) {
                GridRow {
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    ForEach(0..<shape.columns, id: \.self) { column in
                        Text(verbatim: "[\(column)]")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                ForEach(0..<shape.rows, id: \.self) { row in
                    GridRow {
                        Text(verbatim: "[\(row)]")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        ForEach(0..<shape.columns, id: \.self) { column in
                            gridCell(row * shape.columns + column, row: row, column: column)
                                .frame(minWidth: 64, maxWidth: 140)
                        }
                    }
                }
            }
            .padding(.bottom, DesignTokens.Spacing.xs)
        }
    }

    private func gridCell(_ index: Int, row: Int, column: Int) -> some View {
        let cellLabel = "\(label ?? "") [\(row)][\(column)]".trimmingCharacters(in: .whitespaces)
        return VariantValueEditor(
            value: Binding(
                get: { index < items.count ? items[index] : .null },
                set: { new in
                    var a = items
                    guard index < a.count else { return }
                    a[index] = new
                    value = .array(a)
                }),
            dataTypeId: dataTypeId, valueRank: -1, depth: depth + 1)
            .environment(\.valueEditorLabel, cellLabel)
    }

    private func indexLabel(_ index: Int) -> some View {
        Text(verbatim: "[\(index)]")
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .frame(minWidth: 28, alignment: .trailing)
    }

    private func remove(_ index: Int) {
        var a = items
        guard index < a.count else { return }
        a.remove(at: index)
        value = .array(a)
    }

    private func duplicate(_ index: Int) {
        var a = items
        guard index < a.count else { return }
        a.insert(a[index], at: index + 1)
        value = .array(a)
    }

    private func move(_ index: Int, by offset: Int) {
        var a = items
        let target = index + offset
        guard a.indices.contains(index), a.indices.contains(target) else { return }
        a.swapAt(index, target)
        value = .array(a)
    }

    private var pasteResult: Result<[VariantValue], ValueInputError>? {
        guard let type = elementBuiltinType else { return nil }
        return Result { () throws(ValueInputError) -> [VariantValue] in
            try OPCUAValueParser.parseArray(pasteText, builtinType: type)
        }
    }

    private var pasteSheet: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            Text("Paste Values")
                .font(.headline)
            Text("One value per line or separated by semicolons; commas separate values when neither is used.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $pasteText)
                .font(.body.monospaced())
                .frame(minWidth: 380, minHeight: 180)
                .accessibilityLabel(Text("Values"))
            switch pasteResult {
            case .success(let values)?:
                Text("\(values.count) values")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .failure(let error)?:
                Text(verbatim: error.localizedDescription)
                    .font(.caption)
                    .foregroundStyle(Color.statusError)
            case nil:
                EmptyView()
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { showPaste = false }
                    .keyboardShortcut(.cancelAction)
                if !isFixed {
                    Button("Append") { applyPaste(append: true) }
                        .disabled(!pasteIsValid)
                }
                Button("Replace") { applyPaste(append: false) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!pasteIsValid)
            }
        }
        .padding()
    }

    private var pasteIsValid: Bool {
        guard case .success(let values)? = pasteResult else { return false }
        // A matrix keeps its element count.
        return !isFixed || values.count == items.count
    }

    private func applyPaste(append: Bool) {
        guard case .success(let values)? = pasteResult else { return }
        value = .array(append ? items + values : values)
        page = 0
        showPaste = false
    }
}
