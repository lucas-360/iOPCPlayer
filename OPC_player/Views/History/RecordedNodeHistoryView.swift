//
//  RecordedNodeHistoryView.swift
//  OPC_player
//
//  Values of one node recorded in the local history: time range, trend chart
//  for numeric values, table and CSV export.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct RecordedNodeHistoryView: View {
    let nodeId: String
    var displayName: String?
    /// Same NodeIds on different servers are different signals.
    var endpointUrl: String?
    var database: DatabaseManager = .shared

    @Environment(\.dismiss) private var dismiss
    @State private var range: TimeRange = .day
    @State private var customFrom = Date().addingTimeInterval(-3600)
    @State private var customTo = Date()
    @State private var rows: [StoredDataChange] = []
    /// Curve of `rows`, computed when they load (not on every redraw).
    @State private var chartData: HistoryChartData?
    @State private var isLoading = false
    @State private var request = 0

    static let rowLimit = 50_000

    enum TimeRange: String, CaseIterable, Identifiable {
        case hour, day, week, month, all, custom
        var id: Self { self }

        var label: LocalizedStringKey {
            switch self {
            case .hour: return "1 Hour"
            case .day: return "24 Hours"
            case .week: return "7 Days"
            case .month: return "30 Days"
            case .all: return "All"
            case .custom: return "Custom"
            }
        }

        var duration: TimeInterval? {
            switch self {
            case .hour: return 3600
            case .day: return 86_400
            case .week: return 7 * 86_400
            case .month: return 30 * 86_400
            case .all, .custom: return nil
            }
        }
    }

    /// Numeric samples of good values for the chart, in time order.
    static func chartSamples(_ rows: [StoredDataChange]) -> [MonitorSample] {
        rows.compactMap { row -> MonitorSample? in
            guard row.statusCode & 0x8000_0000 == 0, let date = row.date, let text = row.value else { return nil }
            if let number = Double(text), number.isFinite { return MonitorSample(time: date, value: number) }
            switch text.lowercased() {
            case "true": return MonitorSample(time: date, value: 1)
            case "false": return MonitorSample(time: date, value: 0)
            default: return nil
            }
        }
        .sorted { $0.time < $1.time }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            header
            rangeBar
            if let chartData {
                // The Data Monitor's chart: min/max-preserving downsampling,
                // crosshair and min / max lines.
                MonitorTrendChart(
                    series: [MonitorTrendSeries(
                        id: OPCUAMonitoredItem.Key(subscriptionId: 0, monitoredItemId: 0),
                        name: displayName ?? nodeId, nodeId: nodeId,
                        points: chartData.points, stats: chartData.stats)],
                    start: chartData.start, end: chartData.end)
                .frame(minHeight: 180, idealHeight: 240)
            } else if !rows.isEmpty {
                Text("The recorded values are not numeric; they are shown in the table.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            table
            HStack {
                Text("\(rows.count) values")
                    .monospacedDigit()
                if rows.count >= Self.rowLimit {
                    Text("Only the newest \(Self.rowLimit) values of the range are shown.")
                }
                Spacer()
                Button("Export CSV…") { exportCSV() }
                    .disabled(rows.isEmpty)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .padding(DesignTokens.Spacing.xl)
        .frame(minWidth: 720, idealWidth: 860, minHeight: 560, idealHeight: 680)
        .task(id: range) { await load() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
            Text("Recorded History")
                .font(.title3.weight(.semibold))
            Text(verbatim: displayName.map { "\($0) · \(nodeId)" } ?? nodeId)
                .font(.callout.monospaced())
                .textSelection(.enabled)
            if let endpointUrl {
                Text(verbatim: endpointUrl)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var rangeBar: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Picker("Range", selection: $range) {
                ForEach(TimeRange.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if range == .custom {
                DatePicker("From", selection: $customFrom)
                    .labelsHidden()
                DatePicker("To", selection: $customTo)
                    .labelsHidden()
                Button("Apply") { Task { await load() } }
                    .disabled(customFrom >= customTo)
            }
            Spacer()
            if isLoading { ProgressView().controlSize(.small) }
            Button {
                Task { await load() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Reload")
            .accessibilityLabel(Text("Reload"))
        }
        .controlSize(.small)
    }

    private var table: some View {
        Table(rows.reversed()) {
            TableColumn("Time") { row in
                Text(verbatim: row.date?.formatted(.dateTime.year().month().day().hour().minute().second().secondFraction(.fractional(3))) ?? row.timestamp)
                    .monospacedDigit()
            }
            .width(min: 160, ideal: 190)
            TableColumn("Value") { row in
                Text(verbatim: row.value ?? "—")
                    .lineLimit(1)
            }
            TableColumn("Type") { row in
                Text(verbatim: row.dataType ?? "")
            }
            .width(ideal: 80)
            TableColumn("Status") { row in
                Text(verbatim: OPCUAStatusCode(code: row.statusCode).name)
                    .foregroundStyle(row.statusCode == 0 ? Color.secondary : Color.orange)
                    .help(OPCUAStatusCode(code: row.statusCode).explained)
            }
            .width(ideal: 120)
        }
        .overlay {
            if rows.isEmpty && !isLoading {
                ContentUnavailableView("No Recorded Values", systemImage: "chart.xyaxis.line",
                                       description: Text("Nothing was recorded for this node in the selected range."))
            }
        }
    }

    private func load() async {
        request += 1
        let current = request
        isLoading = true
        var from: Date?
        var to: Date?
        if let duration = range.duration {
            from = Date().addingTimeInterval(-duration)
        } else if range == .custom {
            from = customFrom
            to = customTo
        }
        // Newest rows of the range, shown oldest first.
        let loaded = await database.getDataChanges(
            filter: LocalHistoryFilter(endpointUrl: endpointUrl, nodeId: nodeId, from: from, to: to),
            before: nil, limit: Self.rowLimit)
        guard current == request else { return }
        // Loaded newest-received first; the chart and table run along the
        // value's own time.
        rows = loaded.sorted { ($0.timestamp, $0.id) < ($1.timestamp, $1.id) }
        chartData = HistoryChartData(samples: Self.chartSamples(rows), minimumCount: 1)
        isLoading = false
    }

    /// Values and names come from the server: cells a spreadsheet would run
    /// as a formula are defused like in every other CSV export.
    static func csvText(_ rows: [StoredDataChange]) -> String {
        var text = "timestamp_utc,server,node_id,display_name,value,data_type,status,status_name,source_timestamp_utc,server_timestamp_utc,received_utc\n"
        for row in rows {
            let fields = [row.timestamp, row.endpointUrl ?? "", row.nodeId, row.displayName ?? "", row.value ?? "",
                          row.dataType ?? "", String(format: "0x%08X", row.statusCode),
                          OPCUAStatusCode(code: row.statusCode).name,
                          row.sourceTimestamp ?? "", row.serverTimestamp ?? "", row.receivedAt ?? ""]
            text += fields.map { SessionExportWriter.csvField($0, guardFormulas: true) }.joined(separator: ",") + "\n"
        }
        return text
    }

    private func exportCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "iOPCPlayer-\(displayName ?? "Node")-History"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = Self.csvText(rows)
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            ToastManager.shared.success(String(localized: "History exported"), message: url.lastPathComponent)
        } catch {
            ToastManager.shared.error(String(localized: "Export failed"), message: error.localizedDescription)
        }
    }
}
