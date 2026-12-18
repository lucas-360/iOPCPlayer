//
//  ServerTypesView.swift
//  OPC_player
//
//  Structures, unions and enumerations defined by the connected server
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import AppKit
import SwiftUI

struct ServerTypesView: View {
    let model: DataPointExplorerModel
    /// Shows the data points of a type in the Data Points pane.
    let showDataPoints: (String) -> Void

    @State private var selection: String?
    @State private var searchText = ""

    private var registry: CustomTypeRegistry { CustomTypeRegistry.shared }

    private var types: [CustomDataTypeDefinition] {
        let all = registry.customTypes
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return all }
        return all.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.dataTypeId.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        let types = types
        VStack(spacing: 0) {
            HStack(spacing: DesignTokens.Spacing.md) {
                Button {
                    model.identifyServerTypes()
                } label: {
                    Label("Identify Server Types", systemImage: "sparkle.magnifyingglass")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isDiscoveringTypes)
                .help("Browse the Structure and Enumeration type trees and read every server-defined type")

                Button {
                    model.identifyServerTypes(reload: true)
                } label: {
                    Label("Reload Types", systemImage: "arrow.clockwise")
                }
                .disabled(model.isDiscoveringTypes)
                .help("Forget the types read so far and read them again from the server")

                if model.isDiscoveringTypes {
                    ProgressView()
                        .controlSize(.small)
                    Text("Identifying types… \(registry.customTypes.count) resolved")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else if let count = model.discoveredTypeCount {
                    Text("\(count) server types found, \(registry.customTypes.count) resolved")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: DesignTokens.Spacing.md)

                SearchField(text: $searchText, placeholder: "Search types")
                    .frame(maxWidth: 240)
            }
            .controlSize(.small)
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, DesignTokens.Spacing.md)
            .background(.bar)

            Divider()

            HSplitView {
                typeList(types)
                    .frame(minWidth: 240, idealWidth: 300, maxWidth: 440)
                detail
                    .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // List

    private func typeList(_ types: [CustomDataTypeDefinition]) -> some View {
        List(types, selection: $selection) { definition in
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: Self.icon(for: definition))
                    .foregroundStyle(Self.color(for: definition.kind))
                    .frame(width: 18)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: definition.name)
                        .lineLimit(1)
                    Text(verbatim: definition.dataTypeId)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: DesignTokens.Spacing.xs)
                if Self.decodeFailure(of: definition, in: registry) != nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .help("Values of this type could not be decoded")
                        .accessibilityLabel(Text("Decoding failed"))
                }
                Badge(text: Self.kindTitle(for: definition), color: Self.color(for: definition.kind), style: .subtle)
            }
        }
        .overlay {
            if types.isEmpty {
                if !searchText.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else if model.isDiscoveringTypes {
                    ProgressView("Identifying server types…")
                } else if model.discoveredTypeCount == 0 {
                    ContentUnavailableView(
                        "No Server Types",
                        systemImage: "square.stack.3d.up.slash",
                        description: Text("The server defines no structures or enumerations of its own."))
                } else {
                    ContentUnavailableView(
                        "No Server Types Identified",
                        systemImage: "square.stack.3d.up",
                        description: Text("Choose Identify Server Types to read the structures and enumerations the server defines."))
                }
            }
        }
    }

    // Detail

    @ViewBuilder
    private var detail: some View {
        if let id = selection, let definition = registry.definition(for: id) {
            ServerTypeDetailView(definition: definition, model: model, showDataPoints: showDataPoints)
        } else {
            ContentUnavailableView(
                "No Type Selected",
                systemImage: "square.stack.3d.up",
                description: Text("Select a type to see its fields or enumeration values."))
        }
    }

    // Presentation

    static func kindTitle(_ kind: CustomDataTypeDefinition.Kind) -> LocalizedStringKey {
        switch kind {
        case .structure: return "Structure"
        case .structureWithOptionalFields: return "Optional Fields"
        case .union: return "Union"
        case .structureWithSubtypedValues: return "Subtyped Structure"
        case .unionWithSubtypedValues: return "Subtyped Union"
        case .enumeration: return "Enumeration"
        }
    }

    /// OptionSets are enumerations of bits; they get their own title.
    static func kindTitle(for definition: CustomDataTypeDefinition) -> LocalizedStringKey {
        definition.isOptionSet ? "Option Set" : kindTitle(definition.kind)
    }

    /// Why the last value with this type's binary encoding failed to decode.
    static func decodeFailure(of definition: CustomDataTypeDefinition, in registry: CustomTypeRegistry) -> String? {
        guard let encoding = definition.encodingId, encoding != "i=0" else { return nil }
        return registry.decodeFailure(for: encoding)
    }

    static func color(for kind: CustomDataTypeDefinition.Kind) -> Color {
        switch kind {
        case .structure, .structureWithOptionalFields, .structureWithSubtypedValues: return .purple
        case .union, .unionWithSubtypedValues: return .indigo
        case .enumeration: return .teal
        }
    }

    static func icon(for definition: CustomDataTypeDefinition) -> String {
        if definition.isEnumeration { return "list.number" }
        if definition.isUnion { return "square.on.square.dashed" }
        return "square.stack.3d.up"
    }
}

private struct ServerTypeDetailView: View {
    let definition: CustomDataTypeDefinition
    let model: DataPointExplorerModel
    let showDataPoints: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: ServerTypesView.icon(for: definition))
                    .font(.title3)
                    .foregroundStyle(ServerTypesView.color(for: definition.kind))
                    .accessibilityHidden(true)
                Text(verbatim: definition.name)
                    .font(.title3.weight(.semibold))
                    .textSelection(.enabled)
                Badge(text: ServerTypesView.kindTitle(for: definition),
                      color: ServerTypesView.color(for: definition.kind))
                Spacer()
            }

            Grid(alignment: .leading, horizontalSpacing: DesignTokens.Spacing.md, verticalSpacing: DesignTokens.Spacing.xs) {
                GridRow {
                    Text("NodeId").foregroundStyle(.secondary)
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        Text(verbatim: definition.dataTypeId)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(definition.dataTypeId, forType: .string)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .help("Copy NodeId")
                        .accessibilityLabel(Text("Copy NodeId"))
                    }
                }
                if let base = definition.baseDataTypeId, !base.isEmpty {
                    GridRow {
                        Text("Base Type").foregroundStyle(.secondary)
                        Text(verbatim: model.typeName(for: base))
                            .help(base)
                    }
                }
                if let encoding = definition.encodingId, encoding != "i=0" {
                    GridRow {
                        Text("Binary Encoding").foregroundStyle(.secondary)
                        Text(verbatim: encoding)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                    }
                }
                GridRow {
                    Text("Used by").foregroundStyle(.secondary)
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        let count = model.typeUsage[definition.dataTypeId] ?? 0
                        Text("\(count) data points")
                            .monospacedDigit()
                        if count > 0 {
                            Button("Show Data Points") { showDataPoints(definition.dataTypeId) }
                                .controlSize(.small)
                        }
                    }
                }
            }
            .font(.callout)

            if let failure = ServerTypesView.decodeFailure(of: definition, in: CustomTypeRegistry.shared) {
                Label("Values of this type could not be decoded: \(failure)", systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }

            if definition.isEnumeration {
                enumTable
            } else {
                fieldTable
            }
        }
        .padding(DesignTokens.Spacing.lg)
    }

    private var fieldTable: some View {
        Table(definition.fields) {
            TableColumn("Field") { field in
                Text(verbatim: field.name)
                    .fontWeight(.medium)
            }
            .width(min: 100, ideal: 160)

            TableColumn("Data Type") { field in
                Text(verbatim: model.typeName(for: field.dataTypeId))
                    .help(field.dataTypeId)
            }
            .width(min: 100, ideal: 160)

            TableColumn("Array") { field in
                if field.isArray {
                    Text(verbatim: field.arrayDimensions.isEmpty
                         ? "[]" : field.arrayDimensions.map { $0 == 0 ? "" : String($0) }.map { "[\($0)]" }.joined())
                        .font(.callout.monospaced())
                        .accessibilityLabel(Text("Array"))
                }
            }
            .width(min: 40, ideal: 60)

            TableColumn("Optional") { field in
                if field.isOptional {
                    Image(systemName: "checkmark")
                        .accessibilityLabel(Text("Optional"))
                }
            }
            .width(min: 50, ideal: 60)

            TableColumn("Description") { field in
                Text(verbatim: field.description)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(field.description)
            }
        }
        .overlay {
            if definition.fields.isEmpty {
                ContentUnavailableView("No Fields", systemImage: "square.dashed",
                                       description: Text("This structure has no fields."))
            }
        }
    }

    private var enumTable: some View {
        Table(definition.enumFields) {
            TableColumn("Value") { field in
                Text(field.value, format: .number.grouping(.never))
                    .monospacedDigit()
            }
            .width(min: 50, ideal: 70)

            TableColumn("Name") { field in
                Text(verbatim: field.name)
                    .fontWeight(.medium)
            }
            .width(min: 100, ideal: 160)

            TableColumn("Display Name") { field in
                Text(verbatim: field.displayName)
            }
            .width(min: 100, ideal: 160)

            TableColumn("Description") { field in
                Text(verbatim: field.description)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(field.description)
            }
        }
        .overlay {
            if definition.enumFields.isEmpty {
                ContentUnavailableView("No Values", systemImage: "list.number",
                                       description: Text("The server lists no values for this enumeration."))
            }
        }
    }
}
