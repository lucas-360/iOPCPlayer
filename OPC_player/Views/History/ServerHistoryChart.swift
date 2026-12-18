//
//  ServerHistoryChart.swift
//  OPC_player
//
//  Trend of server history values (raw or aggregated) with the Data
//  Monitor's chart: downsampled curve, crosshair, min / max lines
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct ServerHistoryChart: View {
    /// Computed by the owner when the values change (nil: fewer than two
    /// chartable values), so a redraw of the pane does not re-sort them.
    let data: HistoryChartData?
    let name: String

    /// Placeholder identity: the chart's series are keyed like monitored items.
    private static let seriesKey = OPCUAMonitoredItem.Key(subscriptionId: 0, monitoredItemId: 0)

    var body: some View {
        if let data {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                MonitorTrendChart(series: [MonitorTrendSeries(id: Self.seriesKey, name: name, nodeId: name,
                                                              points: data.points, stats: data.stats)],
                                  start: data.start, end: data.end)
                if let stats = data.stats {
                    statistics(stats, first: data.start, last: data.last)
                }
            }
        } else {
            ContentUnavailableView("No Chart for These Values", systemImage: "chart.xyaxis.line",
                                   description: Text("The chart needs at least two numeric or Boolean values with a good or uncertain status."))
        }
    }

    private func statistics(_ stats: MonitorTrendBuffer.Stats, first: Date, last: Date) -> some View {
        let format = MonitorTrendPanel.statFormat
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignTokens.Spacing.lg) {
                statItems(stats, format: format)
                Text("\(first.formatted(date: .abbreviated, time: .standard)) – \(last.formatted(date: .abbreviated, time: .standard))")
            }
            HStack(spacing: DesignTokens.Spacing.md) {
                statItems(stats, format: format)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .monospacedDigit()
    }

    @ViewBuilder
    private func statItems(_ stats: MonitorTrendBuffer.Stats, format: FloatingPointFormatStyle<Double>) -> some View {
        Text("Minimum \(stats.min.value.formatted(format))")
        Text("Maximum \(stats.max.value.formatted(format))")
        Text("Average \(stats.average.formatted(format))")
        Text("\(stats.count) points")
    }
}
