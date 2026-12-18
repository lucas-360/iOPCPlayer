//
//  DataPointTableViews.swift
//  OPC_player
//
//  Table and grouped layouts of the Data Points window, cells and row actions
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

// Table

struct DataPointTable: View {
    @Bindable var model: DataPointExplorerModel
    @Binding var selection: Set<String>

    var body: some View {
        Table(of: DataPointRow.self, selection: $selection, sortOrder: $model.sortOrder) {
            TableColumn("Name", sortUsing: DataPointSort(key: .name)) { row in
                DataPointNameCell(row: row)
                    .onAppear { model.rowDidAppear(row.id) }
                    .onDisappear { model.rowDidDisappear(row.id) }
            }
            .width(min: 140, ideal: 200)

            TableColumn("Path", sortUsing: DataPointSort(key: .path)) { row in
                Text(verbatim: row.path)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .help(row.path)
            }
            .width(min: 120, ideal: 220)

            TableColumn("Data Type", sortUsing: DataPointSort(key: .dataType)) { row in
                DataPointTypeCell(row: row)
            }
            .width(min: 80, ideal: 120)

            TableColumn("Value") { row in
                DataPointValueCell(model: model, id: row.id)
            }
            .width(min: 100, ideal: 200)

            TableColumn("Status") { row in
                DataPointStatusCell(model: model, id: row.id)
            }
            .width(min: 60, ideal: 80)

            TableColumn("Source Time") { row in
                DataPointTimestampCell(model: model, id: row.id)
            }
            .width(min: 80, ideal: 110)

            TableColumn("Access", sortUsing: DataPointSort(key: .access)) { row in
                DataPointAccessLabel(access: row.access)
            }
            .width(min: 46, ideal: 56)

            TableColumn("Log", sortUsing: DataPointSort(key: .logged)) { row in
                DataPointLogToggle(row: row, model: model)
            }
            .width(min: 32, ideal: 40)
        } rows: {
            ForEach(model.rows) { row in
                // Accepted by the Data Monitor drop target.
                TableRow(row)
                    .itemProvider { NodeDragPayload.itemProvider(for: row.dragPayload) }
            }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            DataPointContextMenu(ids: ids, model: model)
        } primaryAction: { ids in
            guard ids.count == 1, let id = ids.first, let row = model.row(for: id) else { return }
            model.writeTarget = row
        }
        // ⌘C: name, NodeId, type and value as tab-separated text.
        .onCopyCommand { DataPointCopy.providers(model: model, ids: selection) }
    }
}

/// Clipboard text of selected rows for ⌘C.
@MainActor
enum DataPointCopy {
    static func providers(model: DataPointExplorerModel, ids: Set<String>) -> [NSItemProvider] {
        guard !ids.isEmpty else { return [] }
        return [NSItemProvider(object: model.exportText(ids: ids, separator: "\t") as NSString)]
    }
}

// Grouped layout

struct DataPointGroupedList: View {
    let model: DataPointExplorerModel
    @Binding var selection: Set<String>
    @Binding var expanded: Set<String>

    var body: some View {
        List(selection: $selection) {
            ForEach(model.groups) { group in
                DisclosureGroup(isExpanded: binding(for: group.id)) {
                    ForEach(group.rows) { row in
                        DataPointListRow(model: model, row: row)
                            .tag(row.id)
                            .itemProvider { NodeDragPayload.itemProvider(for: row.dragPayload) }
                            .onAppear { model.rowDidAppear(row.id) }
                            .onDisappear { model.rowDidDisappear(row.id) }
                    }
                } label: {
                    groupLabel(group)
                }
            }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            DataPointContextMenu(ids: ids, model: model)
        } primaryAction: { ids in
            guard ids.count == 1, let id = ids.first, let row = model.row(for: id) else { return }
            model.writeTarget = row
        }
        .onCopyCommand { DataPointCopy.providers(model: model, ids: selection) }
        .onAppear {
            // Small servers open fully expanded.
            if expanded.isEmpty, model.groups.count <= 20 {
                expanded = Set(model.groups.map(\.id))
            }
        }
    }

    private func groupLabel(_ group: DataPointGroup) -> some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "cube")
                .foregroundStyle(OPCUANodeClass.object.iconColor)
                .accessibilityHidden(true)
            Text(verbatim: group.path)
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.head)
                .help(group.path)
            Spacer(minLength: DesignTokens.Spacing.sm)
            Badge(verbatim: group.rows.count.formatted(), color: .secondary, style: .subtle)
        }
        .contextMenu {
            let ids = Set(group.rows.map(\.id))
            Button("Add All to Data Monitor", systemImage: "waveform.path.ecg") { model.startMonitoring(ids) }
            Button("Log Changes of All", systemImage: "record.circle") { model.startLogging(true, for: ids) }
        }
    }

    private func binding(for id: String) -> Binding<Bool> {
        Binding(
            get: { expanded.contains(id) },
            set: { isOpen in
                if isOpen { expanded.insert(id) } else { expanded.remove(id) }
            })
    }
}

private struct DataPointListRow: View {
    let model: DataPointExplorerModel
    let row: DataPointRow

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            DataPointNameCell(row: row)
                .frame(minWidth: 140, maxWidth: .infinity, alignment: .leading)
            DataPointTypeCell(row: row)
                .font(.caption)
                .frame(width: 120, alignment: .leading)
            DataPointValueCell(model: model, id: row.id)
                .frame(width: 200, alignment: .leading)
            DataPointStatusCell(model: model, id: row.id)
                .frame(width: 70, alignment: .leading)
            DataPointAccessLabel(access: row.access)
                .frame(width: 34, alignment: .leading)
            DataPointLogToggle(row: row, model: model)
        }
    }
}

// Context menu

struct DataPointContextMenu: View {
    let ids: Set<String>
    let model: DataPointExplorerModel

    var body: some View {
        if !ids.isEmpty {
            Button("Add to Data Monitor", systemImage: "waveform.path.ecg") { model.startMonitoring(ids) }
            if ids.allSatisfy(model.loggedIds.contains) {
                Button("Stop Logging Changes", systemImage: "record.circle") { model.startLogging(false, for: ids) }
            } else {
                Button("Log Changes", systemImage: "record.circle.fill") { model.startLogging(true, for: ids) }
            }
            if ids.count == 1, let id = ids.first, let row = model.row(for: id) {
                // Unknown access counts as writable: the sheet reads it again.
                Button(model.isReadOnly ? "Write… (Read-Only Connection)" : "Write…",
                       systemImage: "square.and.pencil") { model.writeTarget = row }
                    .disabled(model.isReadOnly || (row.hasDetails && !row.access.mayWrite))
                    .help(model.isReadOnly ? Text("Read-only connection: writing is turned off.")
                                           : Text("Write a new value to this data point"))
            }
            Button("Read Details Again", systemImage: "arrow.clockwise") { model.reloadDetails(ids) }
            Divider()
            Button("Copy", systemImage: "doc.on.clipboard") { model.copyRows(ids) }
            if ids.count == 1 {
                Button("Copy NodeId", systemImage: "doc.on.doc") { model.copyNodeIds(ids) }
            } else {
                Button("Copy NodeIds", systemImage: "doc.on.doc") { model.copyNodeIds(ids) }
            }
            if ids.count == 1, let id = ids.first, let nodeId = model.item(for: id)?.nodeId {
                Button("Show in Browser", systemImage: "arrow.up.forward.app") { model.showInBrowser(nodeId) }
            }
        }
    }
}

// Cells

struct DataPointNameCell: View {
    let row: DataPointRow

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xs + 2) {
            Image(systemName: row.isCustomType ? "square.stack.3d.up" : OPCUANodeClass.variable.iconName)
                .font(.caption)
                .foregroundStyle(row.isCustomType ? Color.purple : Color.nodeVariable)
                .accessibilityHidden(true)
            Text(verbatim: row.name)
                .lineLimit(1)
        }
        .help(row.id)
    }
}

struct DataPointTypeCell: View {
    let row: DataPointRow

    var body: some View {
        if !row.hasDetails {
            Text(verbatim: "…")
                .foregroundStyle(.tertiary)
                .accessibilityLabel(Text("Loading"))
        } else if row.dataTypeId == nil && row.access == .unreadable {
            Text(verbatim: "?")
                .foregroundStyle(.orange)
                .help("The details of this data point could not be read")
                .accessibilityLabel(Text("Details could not be read"))
        } else if row.dataTypeId == nil {
            Text(verbatim: "—")
                .foregroundStyle(.tertiary)
                .accessibilityLabel(Text("Unknown"))
        } else {
            Text(verbatim: row.isArray ? "\(row.dataTypeName)[]" : row.dataTypeName)
                .foregroundStyle(row.isCustomType ? Color.purple : Color.primary)
                .lineLimit(1)
                .help(row.dataTypeId ?? "")
        }
    }
}

struct DataPointValueCell: View {
    let model: DataPointExplorerModel
    let id: String

    var body: some View {
        if let value = model.values[id] {
            // Same number format as the Data Monitor; raw value on hover.
            let label = MonitorValueLabel(value: value.value.typedValue, font: .callout.monospaced())
            if model.valuesAreStale {
                // Last value read before the connection dropped.
                label
                    .opacity(0.5)
                    .help("Stale: the connection is interrupted")
                    .accessibilityHint(Text("Stale: the connection is interrupted"))
            } else {
                label
            }
        } else {
            Text(verbatim: "—")
                .foregroundStyle(.tertiary)
                .accessibilityLabel(Text("No value read yet"))
        }
    }
}

struct DataPointStatusCell: View {
    let model: DataPointExplorerModel
    let id: String

    var body: some View {
        if let status = model.values[id]?.status {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Circle()
                    .fill(status.isGood ? Color.statusConnected : (status.isBad ? Color.statusError : Color.statusWarning))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(status.isGood ? String(localized: "Good") : status.description)
                    .font(.caption)
                    .lineLimit(1)
            }
            .opacity(model.valuesAreStale ? 0.5 : 1)
        }
    }
}

struct DataPointTimestampCell: View {
    let model: DataPointExplorerModel
    let id: String

    var body: some View {
        if let timestamp = model.values[id]?.sourceTimestamp {
            Text(timestamp, format: .dateTime.hour().minute().second().secondFraction(.fractional(3)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .help(timestamp.formatted(date: .abbreviated, time: .standard))
        }
    }
}

struct DataPointAccessLabel: View {
    let access: DataPointAccess

    var body: some View {
        switch access {
        case .unknown:
            Text(verbatim: "…")
                .foregroundStyle(.tertiary)
                .accessibilityLabel(Text("Loading"))
        case .unreadable:
            Text(verbatim: "?")
                .foregroundStyle(.orange)
                .help("The access level could not be read")
                .accessibilityLabel(Text("Access level unknown"))
        case .none:
            Text(verbatim: "—")
                .foregroundStyle(.secondary)
                .help("No access")
                .accessibilityLabel(Text("No access"))
        case .read:
            Badge(verbatim: "R", color: .secondary, style: .subtle)
                .help("Read only")
                .accessibilityLabel(Text("Read only"))
        case .write:
            Badge(verbatim: "W", color: .orange, style: .subtle)
                .help("Write only")
                .accessibilityLabel(Text("Write only"))
        case .readWrite:
            Badge(verbatim: "RW", color: .green, style: .subtle)
                .help("Read and write")
                .accessibilityLabel(Text("Read and write"))
        }
    }
}

struct DataPointLogToggle: View {
    let row: DataPointRow
    let model: DataPointExplorerModel

    var body: some View {
        Toggle(isOn: Binding(
            get: { row.isLogged },
            set: { model.startLogging($0, for: [row.id]) })) {
            Text("Log changes of \(row.name)")
        }
        .toggleStyle(.checkbox)
        .labelsHidden()
        .help("Log value changes of this data point")
    }
}
