//
//  DataPointChangeLogView.swift
//  OPC_player
//
//  Nodes marked for change logging and their recent value changes
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct DataPointChangeLogView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.openWindow) private var openWindow

    let model: DataPointExplorerModel

    @State private var markedSelection: Set<String> = []
    @State private var searchText = ""
    @State private var changeSelection: Set<OPCUADataChange.ID> = []

    var body: some View {
        // Cached in the model: refreshed when items are added or removed,
        // not on every data batch.
        let monitored = model.monitoredIds
        VStack(spacing: 0) {
            controlBar(monitored: monitored)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.md)
                .background(.bar)
            if !model.isRecording {
                Label("Recording is off. Changes are shown here but not stored in the history.",
                      systemImage: "pause.circle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, DesignTokens.Spacing.lg)
                    .padding(.vertical, DesignTokens.Spacing.sm)
                    .background(Color.orange.opacity(0.08))
            }
            Divider()
            HSplitView {
                markedList(monitored: monitored)
                    .frame(minWidth: 240, idealWidth: 300, maxWidth: 440)
                changesPane
                    .frame(minWidth: 420)
            }
        }
    }

    // Controls

    private func controlBar(monitored: Set<String>) -> some View {
        let unmonitored = model.loggedIds.subtracting(monitored)
        return HStack(spacing: DesignTokens.Spacing.md) {
            Toggle(isOn: Binding(get: { model.isRecording }, set: { model.setRecording($0) })) {
                Text("Record Session")
            }
            .toggleStyle(.switch)
            .fixedSize()
            .help("Record data changes, events, writes and method calls of this session in the local database")

            Toggle("Record only marked nodes", isOn: Binding(
                get: { model.recordOnlyMarked },
                set: { model.setRecordOnlyMarked($0) }))
                .toggleStyle(.checkbox)
                .lineLimit(1)
                .help("When on, only data changes of marked nodes are stored. Events, writes and method calls are always recorded.")

            Spacer(minLength: DesignTokens.Spacing.md)

            if !unmonitored.isEmpty {
                // Long texts: the label shrinks to its icon when narrow.
                ViewThatFits(in: .horizontal) {
                    Label("\(unmonitored.count) marked nodes are not monitored", systemImage: "exclamationmark.triangle.fill")
                        .fixedSize()
                    Label("\(unmonitored.count) not monitored", systemImage: "exclamationmark.triangle.fill")
                        .fixedSize()
                    Image(systemName: "exclamationmark.triangle.fill")
                        .accessibilityLabel(Text("\(unmonitored.count) marked nodes are not monitored"))
                }
                .foregroundStyle(.orange)
                .help("Value changes only arrive for monitored nodes.")
                Button("Monitor All") {
                    model.startMonitoring(unmonitored)
                }
                .fixedSize()
            }

            Button {
                MainWindow.show(using: openWindow)
                navigationState.selectedTab = .history
            } label: {
                Label("Open History", systemImage: "clock.arrow.circlepath")
                    .labelStyle(.iconOnly)
            }
            .help("Show recorded sessions in the History view of the main window")
            .accessibilityLabel(Text("Open History"))
        }
        .controlSize(.small)
    }

    // Marked nodes

    private func markedList(monitored: Set<String>) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text("Marked Nodes")
                    .font(.headline)
                Badge(verbatim: model.loggedIds.count.formatted(), color: .secondary, style: .subtle)
                Spacer()
            }
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.sm)

            List(selection: $markedSelection) {
                ForEach(model.sortedLoggedIds, id: \.self) { id in
                    markedRow(id, isMonitored: monitored.contains(id))
                        .tag(id)
                }
            }
            .contextMenu(forSelectionType: String.self) { ids in
                if !ids.isEmpty {
                    Button("Stop Logging Changes", systemImage: "record.circle") {
                        model.startLogging(false, for: ids)
                    }
                    Button("Add to Data Monitor", systemImage: "waveform.path.ecg") {
                        model.startMonitoring(ids)
                    }
                    Divider()
                    Button(ids.count == 1 ? "Copy NodeId" : "Copy NodeIds", systemImage: "doc.on.doc") {
                        model.copyNodeIds(ids)
                    }
                    if ids.count == 1, let id = ids.first, let nodeId = OPCUANodeId.parse(id) {
                        Button("Show in Browser", systemImage: "arrow.up.forward.app") { model.showInBrowser(nodeId) }
                    }
                }
            }
            .overlay {
                if model.loggedIds.isEmpty {
                    ContentUnavailableView(
                        "No Marked Nodes",
                        systemImage: "record.circle",
                        description: Text("Choose Log Changes for data points in the Data Points view."))
                }
            }
        }
    }

    private func markedRow(_ id: String, isMonitored: Bool) -> some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: isMonitored ? "eye" : "eye.slash")
                .foregroundStyle(isMonitored ? Color.statusConnected : Color.orange)
                .help(isMonitored ? Text("Monitored") : Text("Not monitored, no changes arrive"))
                .accessibilityLabel(isMonitored ? Text("Monitored") : Text("Not monitored"))
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: name(for: id))
                    .lineLimit(1)
                Text(verbatim: id)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private func name(for id: String) -> String {
        model.displayName(for: id) ?? id
    }

    // Recent changes

    private var changes: [OPCUADataChange] {
        let scope = markedSelection.isEmpty ? model.loggedIds : markedSelection
        let query = searchText.trimmingCharacters(in: .whitespaces)
        return viewModel.dataChanges.filter { change in
            let key = change.nodeId.toString()
            guard scope.contains(key) else { return false }
            guard !query.isEmpty else { return true }
            return change.displayName.localizedCaseInsensitiveContains(query)
                || key.localizedCaseInsensitiveContains(query)
                || change.value.value.description.localizedCaseInsensitiveContains(query)
        }
    }

    private var changesPane: some View {
        let changes = changes
        return VStack(spacing: 0) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text("Recent Changes")
                    .font(.headline)
                if !markedSelection.isEmpty {
                    Chip(label: "Selected nodes only", icon: "line.3.horizontal.decrease") {
                        markedSelection = []
                    }
                }
                Spacer()
                SearchField(text: $searchText, placeholder: "Filter changes")
                    .frame(maxWidth: 220)
                Button {
                    DataPointCSVExport.save(Self.csv(changes), suggestedName: String(localized: "Change Log"))
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .buttonStyle(.borderless)
                .disabled(changes.isEmpty)
                .help("Export the listed changes as CSV")
                .accessibilityLabel(Text("Export as CSV"))
            }
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.sm)

            Table(changes, selection: $changeSelection) {
                TableColumn("Time") { change in
                    Text(change.timestamp, format: .dateTime.hour().minute().second().secondFraction(.fractional(3)))
                        .monospacedDigit()
                        .help(change.timestamp.formatted(date: .abbreviated, time: .standard))
                }
                .width(min: 90, ideal: 110)

                TableColumn("Node") { change in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: change.displayName)
                            .lineLimit(1)
                        Text(verbatim: change.nodeId.toString())
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .width(min: 140, ideal: 220)

                TableColumn("Value") { change in
                    StructuredValueLabel(value: change.value.value.typedValue, font: .callout.monospaced())
                }
                .width(min: 120, ideal: 220)

                TableColumn("Status") { change in
                    let status = change.value.status
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        Circle()
                            .fill(status.isGood ? Color.statusConnected : Color.statusError)
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                        Text(status.isGood ? String(localized: "Good") : status.description)
                            .font(.caption)
                    }
                }
                .width(min: 60, ideal: 90)
            }
            .onCopyCommand {
                let picked = changes.filter { changeSelection.contains($0.id) }
                guard !picked.isEmpty else { return [] }
                return [NSItemProvider(object: Self.text(picked, separator: "\t") as NSString)]
            }
            .overlay {
                if changes.isEmpty {
                    if searchText.isEmpty {
                        ContentUnavailableView(
                            "No Changes Yet",
                            systemImage: "waveform.path.ecg",
                            description: Text("Changes of marked, monitored nodes appear here as they arrive."))
                    } else {
                        ContentUnavailableView.search(text: searchText)
                    }
                }
            }

            Text("Only the most recent changes are kept here. Recorded sessions are in the History view.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .padding(.vertical, DesignTokens.Spacing.xs + 2)
        }
    }

    // Export

    private static func csv(_ changes: [OPCUADataChange]) -> String {
        text(changes, separator: ",")
    }

    /// Time, node, value and status per change (tab-separated for ⌘C).
    private static func text(_ changes: [OPCUADataChange], separator: Character) -> String {
        var lines = [DataPointExport.line(["Time", "Name", "NodeId", "Value", "Status"], separator: separator)]
        for change in changes {
            let status = change.value.status
            lines.append(DataPointExport.line([
                DataPointExport.timestamp(change.timestamp), change.displayName, change.nodeId.toString(),
                change.value.value.typedValue.resolved.displayText,
                status.isGood ? "Good" : status.name
            ], separator: separator))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
