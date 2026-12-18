//
//  CrossServerMonitorView.swift
//  OPC_player
//
//  "All Servers Monitor": the monitored items of every pool connection in
//  one table with a Server column, a shared trend of selected items from
//  different servers, and "Compare on Other Servers"
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

/// One monitored item of one connection. Ids repeat across servers (they
/// start at 1 everywhere), so the row id carries the connection. The sort
/// columns are stored (Sendable key paths for the table).
nonisolated struct CrossServerRow: Identifiable, Sendable {
    nonisolated struct ID: Hashable, Sendable {
        let connection: UUID
        let key: OPCUAMonitoredItem.Key
    }

    let id: ID
    let serverName: String
    let item: OPCUAMonitoredItem
    /// The connection is down or reconnecting: the value is the last known one.
    let isStale: Bool
    let name: String
    let nodeIdText: String
    let valueText: String
    /// The value as the server sent it (tooltip of the formatted one).
    let rawValueText: String
    let statusText: String
    let sourceTime: Date
    let serverTime: Date
}

extension CrossServerRow {
    /// `registry` is the item's own connection's: structures of another
    /// server must not be decoded with the active connection's types.
    @MainActor
    init(connection: UUID, serverName: String, item: OPCUAMonitoredItem, isStale: Bool,
         registry: CustomTypeRegistry) {
        self.id = ID(connection: connection, key: item.id)
        self.serverName = serverName
        self.item = item
        self.isStale = isStale
        self.name = item.displayName
        self.nodeIdText = item.nodeId.toString()
        // Numbers in the same format as the Data Monitor (decimal comma in
        // German, no grouping); structures decoded with their server's types.
        self.rawValueText = item.lastValue.map { registry.describe($0.value.typedValue) } ?? ""
        self.valueText = item.lastValue.map {
            MonitorNumberFormat.text($0.value.typedValue, describe: registry.describe)
        } ?? ""
        self.statusText = item.lastValue.map { $0.status.description } ?? ""
        self.sourceTime = item.lastValue?.sourceTimestamp ?? .distantPast
        self.serverTime = item.lastValue?.serverTimestamp ?? .distantPast
    }
}

/// Heights of the table and the trend pane in the window's split view.
/// The split view moves its divider as soon as the trend pane's limits
/// change: selecting the first row opens the chart, clearing the selection
/// shrinks it back to the slim bar.
nonisolated enum CrossServerTrendMetrics {
    static let tableMinHeight: CGFloat = 220

    static func minHeight(hasSelection: Bool) -> CGFloat {
        hasSelection ? 160 : 40
    }

    static func idealHeight(hasSelection: Bool) -> CGFloat {
        hasSelection ? 200 : 44
    }

    static func maxHeight(hasSelection: Bool) -> CGFloat {
        hasSelection ? .infinity : 44
    }
}

struct CrossServerMonitorView: View {
    @Environment(ConnectionPool.self) private var pool
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.openWindow) private var openWindow
    @AppStorage(MonitorTrendWindow.storageKey) private var window: MonitorTrendWindow = .fiveMinutes
    @AppStorage("monitorTrendNormalized") private var normalized = false

    @State private var selection = Set<CrossServerRow.ID>()
    @State private var search = ""
    @State private var sortOrder = [KeyPathComparator(\CrossServerRow.serverName)]
    @State private var compareTarget: SheetTarget?
    @State private var writeTarget: SheetTarget?

    private static let timeFormat = Date.FormatStyle(date: .omitted, time: .standard)

    var body: some View {
        let rows = makeRows()
        VSplitView {
            VStack(spacing: 0) {
                toolbar(count: rows.count, chosen: rows.filter { selection.contains($0.id) })
                Divider()
                if rows.isEmpty {
                    EmptyStateView(icon: "square.grid.3x3.topleft.filled", title: "No Monitored Items",
                                   message: "Monitored items of every open connection appear here, each with its server.")
                } else {
                    table(rows)
                }
            }
            .frame(minHeight: CrossServerTrendMetrics.tableMinHeight)
            trendPanel(rows)
        }
        .navigationTitle(Text("All Servers Monitor"))
        .searchable(text: $search, placement: .toolbar, prompt: Text("Filter by server, name or NodeId"))
        .onDeleteCommand {
            stopMonitoring(rows.filter { selection.contains($0.id) })
        }
        // The sheets keep the item they opened with: a reconnect gives the
        // live rows new ids, and a stopped item leaves the table.
        .sheet(item: $compareTarget) { target in
            if let connection = connection(of: target.id) {
                CrossServerCompareView(source: connection, item: target.item)
                    .environment(pool)
            } else {
                ConnectionGoneSheet()
            }
        }
        .sheet(item: $writeTarget) { target in
            if let connection = connection(of: target.id) {
                MonitorWriteValueSheet(item: target.item)
                    .environment(connection.viewModel)
            } else {
                ConnectionGoneSheet()
            }
        }
    }

    private struct SheetTarget: Identifiable {
        let id: CrossServerRow.ID
        let item: OPCUAMonitoredItem

        init(_ row: CrossServerRow) {
            id = row.id
            item = row.item
        }
    }

    // Rows

    private func makeRows() -> [CrossServerRow] {
        let needle = search.trimmingCharacters(in: .whitespaces)
        var rows: [CrossServerRow] = []
        for connection in pool.connections {
            let viewModel = connection.viewModel
            let name = ServerNaming.displayName(for: viewModel, in: pool)
            let stale = !viewModel.isConnected || viewModel.isReconnecting || AttentionRules.reconnectStopped(viewModel)
            let registry = viewModel.opcuaService.typeRegistry
            for item in viewModel.monitorStore.items {
                let row = CrossServerRow(connection: connection.id, serverName: name, item: item, isStale: stale,
                                         registry: registry)
                if needle.isEmpty || row.serverName.localizedCaseInsensitiveContains(needle)
                    || row.name.localizedCaseInsensitiveContains(needle)
                    || row.nodeIdText.localizedCaseInsensitiveContains(needle) {
                    rows.append(row)
                }
            }
        }
        return rows.sorted(using: sortOrder)
    }

    private func toolbar(count: Int, chosen: [CrossServerRow]) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            Text("\(count) items on \(pool.connections.count { !$0.viewModel.monitorStore.items.isEmpty }) servers")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            // The hint on selecting rows sits in the trend bar below.
            Spacer(minLength: DesignTokens.Spacing.sm)
            selectionActions(chosen)
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.sm)
    }

    /// The context menu's actions for the selection, reachable by keyboard.
    private func selectionActions(_ chosen: [CrossServerRow]) -> some View {
        let first = chosen.first
        let viewModel = first.flatMap { connection(of: $0.id) }?.viewModel
        let single = chosen.count == 1 && viewModel != nil
        let readOnly = viewModel?.isReadOnly ?? false
        return HStack(spacing: DesignTokens.Spacing.xs) {
            Button {
                if let first { compareTarget = SheetTarget(first) }
            } label: {
                Label("Compare on Other Servers…", systemImage: "rectangle.split.3x1")
            }
            .disabled(!single || pool.connectedCount < 2)
            .help(Text("Find the node with the same browse path on the other connections and show the values side by side"))
            Button {
                if let first { writeTarget = SheetTarget(first) }
            } label: {
                Label("Write Value…", systemImage: "square.and.pencil")
            }
            .disabled(!single || readOnly || !(viewModel?.isConnected ?? false))
            .help(readOnly ? Text("Read-only connection: writing is turned off for this server")
                           : Text("Write a new value to this node on its server"))
            Button {
                if let first { openHistory(chosen.filter { $0.id.connection == first.id.connection }) }
            } label: {
                Label("Open History", systemImage: "clock.arrow.circlepath")
            }
            .disabled(first == nil)
            .help(Text("Open the selected items of one server in the History view"))
            Button(role: .destructive) {
                stopMonitoring(chosen)
            } label: {
                Label("Stop Monitoring", systemImage: "stop.circle")
            }
            .disabled(chosen.isEmpty)
            .help(Text("Stop monitoring the selected items on their servers (Delete)"))
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .fixedSize()
    }

    private func table(_ rows: [CrossServerRow]) -> some View {
        Table(rows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Server", value: \.serverName) { row in
                HStack(spacing: DesignTokens.Spacing.xs) {
                    if row.isStale {
                        Image(systemName: "clock.badge.exclamationmark")
                            .foregroundStyle(Color.statusConnecting)
                            .help(Text("Connection interrupted: last known value"))
                            .accessibilityLabel(Text("Stale"))
                    }
                    Text(verbatim: row.serverName).lineLimit(1)
                }
            }
            .width(min: 100, ideal: 150)
            TableColumn("Name", value: \.name) { row in
                Text(verbatim: row.name).lineLimit(1)
                    .help(Text(verbatim: row.nodeIdText))
            }
            .width(min: 100, ideal: 180)
            TableColumn("Value", value: \.valueText) { row in
                Text(verbatim: row.valueText)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(Text(verbatim: row.rawValueText))
                    .foregroundStyle(row.isStale ? Color.secondary
                                     : (row.item.lastValue?.status.monitorValueColor ?? Color.primary))
            }
            .width(min: 80, ideal: 140)
            TableColumn("Status", value: \.statusText) { row in
                if let value = row.item.lastValue {
                    DataQualityIndicator(quality: value.status.monitorQuality, showLabel: true)
                        .help(Text(verbatim: value.status.explained))
                }
            }
            .width(min: 70, ideal: 90)
            TableColumn("Source Time", value: \.sourceTime) { row in
                timeText(row.item.lastValue?.sourceTimestamp)
            }
            .width(min: 70, ideal: 90)
            TableColumn("Server Time", value: \.serverTime) { row in
                timeText(row.item.lastValue?.serverTimestamp)
            }
            .width(min: 70, ideal: 90)
            TableColumn("NodeId", value: \.nodeIdText) { row in
                Text(verbatim: row.nodeIdText)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .width(min: 90, ideal: 160)
        }
        .contextMenu(forSelectionType: CrossServerRow.ID.self) { ids in
            menu(for: ids, rows: rows)
        } primaryAction: { ids in
            if let id = ids.first { showInDataMonitor(id) }
        }
    }

    private func timeText(_ date: Date?) -> some View {
        Text(verbatim: date.map { $0.formatted(Self.timeFormat) } ?? "")
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    // Actions (always on the item's own connection)

    @ViewBuilder
    private func menu(for ids: Set<CrossServerRow.ID>, rows: [CrossServerRow]) -> some View {
        let chosen = rows.filter { ids.contains($0.id) }
        if let first = chosen.first, let connection = connection(of: first.id) {
            let viewModel = connection.viewModel
            Button(String(localized: "Show in Data Monitor")) { showInDataMonitor(first.id) }
            Button(String(localized: "Open History")) {
                openHistory(chosen.filter { $0.id.connection == first.id.connection })
            }
            if chosen.count == 1 {
                Button(String(localized: "Write Value…")) { writeTarget = SheetTarget(first) }
                    .disabled(viewModel.isReadOnly || !viewModel.isConnected)
                    .help(viewModel.isReadOnly ? Text("Read-only connection: writing is turned off for this server")
                                               : Text("Write a new value to this node on its server"))
                Button(String(localized: "Compare on Other Servers…")) { compareTarget = SheetTarget(first) }
                    .disabled(pool.connectedCount < 2)
                    .help(Text("Find the node with the same browse path on the other connections and show the values side by side"))
            }
            Divider()
            Button(String(localized: "Copy NodeId")) {
                let text = chosen.map(\.nodeIdText).joined(separator: "\n")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            Divider()
            Button(String(localized: "Stop Monitoring"), role: .destructive) {
                stopMonitoring(chosen)
            }
        }
    }

    private func connection(of id: CrossServerRow.ID) -> ServerConnection? {
        pool.connections.first { $0.id == id.connection }
    }

    private func showInDataMonitor(_ id: CrossServerRow.ID) {
        pool.activate(id.connection, navigationState: navigationState)
        navigationState.monitorSelectedItemID = id.key
        if navigationState.isMonitorPoppedOut {
            openWindow(id: WindowID.monitor)
        } else {
            navigationState.selectedTab = .monitor
            MainWindow.show(using: openWindow)
        }
    }

    private func openHistory(_ rows: [CrossServerRow]) {
        guard let first = rows.first else { return }
        pool.activate(first.id.connection, navigationState: navigationState)
        navigationState.openHistory(.init(nodeIds: rows.map(\.item.nodeId), displayNames: rows.map(\.name)))
        MainWindow.show(using: openWindow)
    }

    private func stopMonitoring(_ rows: [CrossServerRow]) {
        let grouped = Dictionary(grouping: rows, by: \.id.connection)
        for (id, group) in grouped {
            guard let viewModel = pool.connections.first(where: { $0.id == id })?.viewModel else { continue }
            Task { await viewModel.stopMonitoring(group.map(\.item)) }
        }
        selection.subtract(rows.map(\.id))
    }

    // Shared trend

    /// Without a selection only a slim bar with the hint, so the table keeps
    /// the height; the chart area opens once rows are selected.
    @ViewBuilder
    private func trendPanel(_ rows: [CrossServerRow]) -> some View {
        let chosen = rows.filter { selection.contains($0.id) }
        VStack(spacing: 0) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text("Trend")
                    .font(.headline)
                if chosen.isEmpty {
                    Text("Select one or more rows, also from different servers.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(-1)
                } else if chosen.count > MonitorTrendPanel.maxSeries {
                    Text("First \(MonitorTrendPanel.maxSeries) of \(chosen.count) selected items")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: DesignTokens.Spacing.sm)
                Toggle("Normalize", isOn: $normalized)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Scale every curve to 0–100 % of its range in the window, to compare signals of different size")
                Picker("Time Window", selection: $window) {
                    ForEach(MonitorTrendWindow.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .controlSize(.small)
                .help("Time window of the trend")
            }
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.sm)
            .background(.regularMaterial)
            if chosen.isEmpty {
                Spacer(minLength: 0)
            } else {
                Divider()
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    trendContent(Array(chosen.prefix(MonitorTrendPanel.maxSeries)), now: context.date)
                }
            }
        }
        .frame(minHeight: CrossServerTrendMetrics.minHeight(hasSelection: !chosen.isEmpty),
               idealHeight: CrossServerTrendMetrics.idealHeight(hasSelection: !chosen.isEmpty),
               maxHeight: CrossServerTrendMetrics.maxHeight(hasSelection: !chosen.isEmpty))
    }

    @ViewBuilder
    private func trendContent(_ rows: [CrossServerRow], now: Date) -> some View {
        let start = now.addingTimeInterval(-window.seconds)
        let series = Self.series(for: rows, from: start, to: now, pool: pool)
        if series.allSatisfy({ $0.points.count < 2 }) {
            EmptyStateView(icon: "chart.xyaxis.line", title: "Collecting Data",
                           message: "The trend appears once enough numeric values arrived in the time window.")
        } else {
            MonitorTrendChart(series: series, start: start, end: now, normalized: normalized && series.count > 1)
                .padding(DesignTokens.Spacing.md)
        }
    }

    /// Curves on the local clock: each server's samples are shifted by its
    /// own clock offset, so PLCs with skewed clocks line up.
    static func series(for rows: [CrossServerRow], from start: Date, to end: Date,
                       pool: ConnectionPool) -> [MonitorTrendSeries] {
        let budget = max(200, MonitorTrendPanel.pointBudget / max(rows.count, 1))
        var used: Set<String> = []
        return rows.enumerated().map { index, row in
            var name = "\(row.serverName): \(row.name)"
            if !used.insert(name).inserted {
                name += " (\(index + 1))"
                used.insert(name)
            }
            let store = pool.connections.first { $0.id == row.id.connection }?.viewModel.monitorStore
            let trend = store?.trend(for: row.item)
            let offset = trend?.clockOffset ?? 0
            let samples = trend?.samples(from: start.addingTimeInterval(offset), to: end.addingTimeInterval(offset)) ?? []
            let shifted = samples.map { MonitorSample(time: $0.time.addingTimeInterval(-offset), value: $0.value) }
            // Series ids only need to be unique within this chart.
            let id = OPCUAMonitoredItem.Key(subscriptionId: UInt32(truncatingIfNeeded: index), monitoredItemId: .max)
            return MonitorTrendSeries(id: id, name: name, nodeId: row.nodeIdText,
                                      points: MonitorTrendBuffer.downsample(shifted[...], maxPoints: budget),
                                      stats: MonitorTrendBuffer.stats(of: shifted))
        }
    }
}

/// A sheet whose connection was closed while it opened: says so and closes.
private struct ConnectionGoneSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.md) {
            Text("The connection of this item was closed.")
                .font(.headline)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button(String(localized: "Close")) { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(minWidth: 320)
    }
}
