//
//  MonitorTrendChart.swift
//  OPC_player
//
//  Dashboard trend: time axis, selectable window, several items, crosshair and export
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import Charts
import UniformTypeIdentifiers

/// One curve of the trend chart.
struct MonitorTrendSeries: Identifiable {
    let id: OPCUAMonitoredItem.Key
    let name: String
    let nodeId: String
    /// Downsampled samples inside the window.
    let points: [MonitorSample]
    /// Window statistics from all samples (not the downsampled ones).
    let stats: MonitorTrendBuffer.Stats?
}

/// Trend of up to `maxSeries` items over a time window ending at the
/// server's "now" (or at the moment of the pause).
struct MonitorTrendPanel: View {
    let items: [OPCUAMonitoredItem]
    let store: MonitorSessionStore
    var isCompact = false
    var showTimestamp = true

    @AppStorage(MonitorTrendWindow.storageKey) private var window: MonitorTrendWindow = .fiveMinutes
    @AppStorage("monitorTrendNormalized") private var normalized = false

    static let maxSeries = 8
    /// Locale-aware three-decimal format (server history statistics).
    static let statFormat = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(3))
    /// Points per chart; split between the curves.
    static let pointBudget = 1_500

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(isCompact ? DesignTokens.Spacing.sm : DesignTokens.Spacing.md)
                .background(.regularMaterial)
            Divider()
            if store.isPaused {
                content(now: store.pausedAt ?? .now)
            } else {
                // The window keeps sliding when no new values arrive.
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    content(now: context.date)
                }
            }
        }
    }

    // Header

    private var header: some View {
        HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
            if items.count == 1, let item = items.first {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                    Text(verbatim: item.displayName)
                        .font(isCompact ? .headline : .title3.weight(.semibold))
                        .lineLimit(1)
                    Text(verbatim: item.monitorNodeIdKey)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .layoutPriority(1)
                Spacer(minLength: DesignTokens.Spacing.sm)
                if let value = item.lastValue {
                    valueBadge(value)
                }
            } else {
                Text("\(items.count) items")
                    .font(isCompact ? .headline : .title3.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: DesignTokens.Spacing.sm)
                Toggle("Normalize", isOn: $normalized)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Scale every curve to 0–100 % of its range in the window, to compare signals of different size")
            }
            windowControls
        }
    }

    private func valueBadge(_ value: OPCUADataValue) -> some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            StructuredValueLabel(value: value.value.typedValue,
                                 font: .system(size: isCompact ? 16 : 22, weight: .bold, design: .rounded))
                .foregroundStyle(value.status.monitorValueColor)
                .monospacedDigit()
                .minimumScaleFactor(0.5)
                .lineLimit(1)
            DataQualityIndicator(quality: value.status.monitorQuality, showLabel: !isCompact)
        }
    }

    private var windowControls: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Button {
                if let next = window.zoomedIn { window = next }
            } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .disabled(window.zoomedIn == nil)
            .help("Zoom In")
            .accessibilityLabel(Text("Zoom In"))

            Picker("Time Window", selection: $window) {
                ForEach(MonitorTrendWindow.allCases) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .help("Time window of the trend")

            Button {
                if let next = window.zoomedOut { window = next }
            } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .disabled(window.zoomedOut == nil)
            .help("Zoom Out")
            .accessibilityLabel(Text("Zoom Out"))

            exportMenu
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
    }

    private var exportMenu: some View {
        Menu {
            Button("Export Trend as CSV…") { exportCSV() }
            Button("Export Chart as PNG…") { exportPNG() }
            Button("Copy Trend Data") {
                MonitorExport.copy(MonitorExport.trendTable(exportSeries(now: endDate(now: .now)), separator: "\t"))
            }
        } label: {
            Image(systemName: "square.and.arrow.up")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Export the trend shown")
        .accessibilityLabel(Text("Export Trend"))
    }

    // Content

    @ViewBuilder
    private func content(now: Date) -> some View {
        let end = endDate(now: now)
        let start = end.addingTimeInterval(-window.seconds)
        let series = makeSeries(from: start, to: end)
        if series.allSatisfy({ $0.points.count < 2 }) {
            if items.allSatisfy({ item in item.lastValue.map { MonitorSessionStore.chartValue(of: $0.value) == nil } ?? false }) {
                EmptyStateView(icon: "chart.xyaxis.line", title: "No Chart for This Value",
                               message: "Only numeric values can be charted.")
            } else {
                EmptyStateView(icon: "chart.xyaxis.line", title: "Collecting Data",
                               message: "The trend appears once enough values arrived in the time window.")
            }
        } else {
            MonitorTrendChart(series: series, start: start, end: end,
                              normalized: normalized && series.count > 1, isCompact: isCompact)
                .padding(isCompact ? DesignTokens.Spacing.sm : DesignTokens.Spacing.md)
            if series.count == 1, let only = series.first, let item = items.first {
                Divider()
                statistics(only, item: item)
                    .padding(isCompact ? DesignTokens.Spacing.sm : DesignTokens.Spacing.md)
                    .background(.regularMaterial)
            }
        }
    }

    /// The newest sample time: the server clock, so a skewed clock doesn't
    /// push the curve out of the window.
    private func endDate(now: Date) -> Date {
        now.addingTimeInterval(store.clockOffset(for: Array(items.prefix(Self.maxSeries))))
    }

    private func makeSeries(from start: Date, to end: Date) -> [MonitorTrendSeries] {
        let budget = max(200, Self.pointBudget / max(items.count, 1))
        let shown = Array(items.prefix(Self.maxSeries))
        let names = Self.seriesNames(shown.map(\.displayName))
        return zip(shown, names).map { item, name in
            let samples = store.trend(for: item)?.samples(from: start, to: end) ?? []
            return MonitorTrendSeries(id: item.id, name: name, nodeId: item.monitorNodeIdKey,
                                      points: MonitorTrendBuffer.downsample(samples, maxPoints: budget),
                                      stats: MonitorTrendBuffer.stats(of: samples))
        }
    }

    private func statistics(_ series: MonitorTrendSeries, item: OPCUAMonitoredItem) -> some View {
        let trend = store.trend(for: item)
        // Whole numbers for integer types, the card value format otherwise.
        let integer = MonitorNumberFormat.isInteger(item.lastValue?.value.typedValue)
        let format: (Double) -> String = { MonitorNumberFormat.statistic($0, integer: integer) }
        // Four cards side by side while their titles fit, then two rows of two.
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: isCompact ? DesignTokens.Spacing.md : DesignTokens.Spacing.xl) {
                statCards(series, trend: trend, format: format, showSession: true)
            }
            HStack(spacing: DesignTokens.Spacing.md) {
                statCards(series, trend: trend, format: format, showSession: false)
            }
            Grid(alignment: .leading, horizontalSpacing: DesignTokens.Spacing.md,
                 verticalSpacing: DesignTokens.Spacing.xs) {
                GridRow {
                    minimumCard(series, format: format)
                    maximumCard(series, format: format)
                }
                GridRow {
                    averageCard(series)
                    samplesCard(series)
                }
            }
        }
    }

    private func minimumCard(_ series: MonitorTrendSeries, format: (Double) -> String) -> some View {
        StatCard(title: "Minimum", value: series.stats.map { format($0.min.value) } ?? "-",
                 icon: "arrow.down", color: .red, isCompact: isCompact)
            .help(Text("Lowest value in the last \(Text(window.label))"))
    }

    private func maximumCard(_ series: MonitorTrendSeries, format: (Double) -> String) -> some View {
        StatCard(title: "Maximum", value: series.stats.map { format($0.max.value) } ?? "-",
                 icon: "arrow.up", color: .green, isCompact: isCompact)
            .help(Text("Highest value in the last \(Text(window.label))"))
    }

    /// An average has decimals also for integer types.
    private func averageCard(_ series: MonitorTrendSeries) -> some View {
        StatCard(title: "Average",
                 value: series.stats.map { MonitorNumberFormat.statistic($0.average, integer: false) } ?? "-",
                 icon: "equal", color: .blue, isCompact: isCompact)
            .help(Text("Average of the samples in the last \(Text(window.label))"))
    }

    private func samplesCard(_ series: MonitorTrendSeries) -> some View {
        StatCard(title: "Samples", value: series.stats.map { "\($0.count)" } ?? "0",
                 icon: "number", color: .secondary, isCompact: isCompact)
            .help(Text("Samples in the last \(Text(window.label))"))
    }

    @ViewBuilder
    private func statCards(_ series: MonitorTrendSeries, trend: MonitorTrendBuffer?,
                           format: (Double) -> String, showSession: Bool) -> some View {
        minimumCard(series, format: format)
        maximumCard(series, format: format)
        averageCard(series)
        samplesCard(series)
        if showSession, let trend, let low = trend.sessionMin, let high = trend.sessionMax {
            StatCard(title: "Range Since Added",
                     value: "\(format(low.value)) … \(format(high.value))",
                     icon: "arrow.up.and.down", color: .secondary, isCompact: isCompact)
                .help(Text("Minimum at \(low.time.formatted(date: .omitted, time: .standard)), maximum at \(high.time.formatted(date: .omitted, time: .standard)), since the item was added or the trends were reset"))
        }
    }

    // Export

    /// Equal display names get a number ("Name (2)"): the same node in two
    /// subscriptions is two series, and legend and CSV header must tell them apart.
    static func seriesNames(_ displayNames: [String]) -> [String] {
        var seen: [String: Int] = [:]
        return displayNames.map { name in
            let count = seen[name, default: 0] + 1
            seen[name] = count
            return count > 1 ? "\(name) (\(count))" : name
        }
    }

    private func exportSeries(now: Date) -> [(name: String, nodeId: String, samples: [MonitorSample])] {
        let start = now.addingTimeInterval(-window.seconds)
        let shown = Array(items.prefix(Self.maxSeries))
        return zip(shown, Self.seriesNames(shown.map(\.displayName))).map { item, name in
            (name, item.monitorNodeIdKey,
             Array(store.trend(for: item)?.samples(from: start, to: now) ?? []))
        }
    }

    private func exportCSV() {
        let end = store.isPaused ? endDate(now: store.pausedAt ?? .now) : endDate(now: .now)
        let text = MonitorExport.trendTable(exportSeries(now: end))
        MonitorExport.save(Data(text.utf8), suggestedName: "Trend \(MonitorExport.fileStamp()).csv", type: .commaSeparatedText)
    }

    private func exportPNG() {
        let end = store.isPaused ? endDate(now: store.pausedAt ?? .now) : endDate(now: .now)
        let start = end.addingTimeInterval(-window.seconds)
        let chart = MonitorTrendChart(series: makeSeries(from: start, to: end), start: start, end: end,
                                      normalized: normalized && items.count > 1, isCompact: false,
                                      interactive: false)
            .padding(24)
            .frame(width: 1400, height: 700)
            .background(Color.white)
            .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: chart)
        renderer.scale = 2
        guard let image = renderer.cgImage,
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            ToastManager.shared.error(String(localized: "Export failed"))
            return
        }
        MonitorExport.save(data, suggestedName: "Trend \(MonitorExport.fileStamp()).png", type: .png)
    }
}

/// The Swift Charts part: lines over a date axis, a crosshair with the
/// values at the pointer, optional per-curve normalization.
struct MonitorTrendChart: View {
    let series: [MonitorTrendSeries]
    let start: Date
    let end: Date
    var normalized = false
    var isCompact = false
    var interactive = true

    @State private var selectedTime: Date?

    private static let valueFormat = FloatingPointFormatStyle<Double>.number.precision(.significantDigits(1...6))

    var body: some View {
        Chart {
            ForEach(series) { entry in
                let scale = normalization(of: entry)
                ForEach(Array(entry.points.enumerated()), id: \.offset) { _, point in
                    LineMark(x: .value("Time", point.time),
                             y: .value("Value", scale(point.value)),
                             series: .value("Item", entry.name))
                        .foregroundStyle(by: .value("Item", entry.name))
                        .lineStyle(StrokeStyle(lineWidth: series.count > 1 ? 1.5 : 2))
                }
            }
            if series.count == 1, let only = series.first, let stats = only.stats, !normalized {
                RuleMark(y: .value("Min", stats.min.value))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 5]))
                    .foregroundStyle(.red.opacity(0.5))
                RuleMark(y: .value("Max", stats.max.value))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 5]))
                    .foregroundStyle(.green.opacity(0.5))
            }
            if interactive, let selectedTime {
                RuleMark(x: .value("Selected", selectedTime))
                    .foregroundStyle(Color.secondary.opacity(0.6))
                    .annotation(position: .top, spacing: 4,
                                overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        crosshairLabel(at: selectedTime)
                    }
            }
        }
        .chartXScale(domain: start...end)
        .chartYScale(domain: .automatic(includesZero: false))
        .chartLegend(series.count > 1 ? .visible : .hidden)
        .chartLegend(position: .bottom, alignment: .leading)
        .chartXSelection(value: $selectedTime)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: isCompact ? 4 : 6)) { _ in
                AxisGridLine()
                AxisTick()
                AxisValueLabel(format: Self.axisFormat(start: start, end: end))
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let v = value.as(Double.self) {
                        Text(normalized ? "\(v.formatted(.number.precision(.fractionLength(0)))) %"
                                        : v.formatted(.number.precision(.fractionLength(0...2))))
                            .font(.caption2)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Trend chart"))
        .accessibilityValue(Text(verbatim: accessibilitySummary))
    }

    /// Identity, or 0–100 % of the curve's window range.
    private func normalization(of entry: MonitorTrendSeries) -> (Double) -> Double {
        guard normalized, let stats = entry.stats, stats.max.value > stats.min.value else { return { $0 } }
        let low = stats.min.value, range = stats.max.value - low
        return { ($0 - low) / range * 100 }
    }

    private func crosshairLabel(at time: Date) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(time, format: Self.showsDays(start: start, end: end)
                 ? .dateTime.month(.abbreviated).day().hour().minute().second()
                 : .dateTime.hour().minute().second().secondFraction(.fractional(1)))
                .font(.caption2.weight(.semibold))
            ForEach(series) { entry in
                if let sample = Self.nearest(in: entry.points, to: time) {
                    Text(verbatim: "\(entry.name): \(sample.value.formatted(Self.valueFormat))")
                        .font(.caption2)
                        .lineLimit(1)
                }
            }
        }
        .padding(6)
        .background(.regularMaterial, in: .rect(cornerRadius: 6))
    }

    /// Ranges longer than a day (server history) label the day too; times
    /// alone would repeat for every day.
    nonisolated static func showsDays(start: Date, end: Date) -> Bool {
        abs(end.timeIntervalSince(start)) > 24 * 60 * 60
    }

    nonisolated static func axisFormat(start: Date, end: Date) -> Date.FormatStyle {
        showsDays(start: start, end: end)
            ? .dateTime.month(.abbreviated).day().hour().minute()
            : .dateTime.hour().minute().second()
    }

    static func nearest(in points: [MonitorSample], to time: Date) -> MonitorSample? {
        guard !points.isEmpty else { return nil }
        var low = 0, high = points.count
        while low < high {
            let mid = (low + high) / 2
            if points[mid].time < time { low = mid + 1 } else { high = mid }
        }
        if low == 0 { return points[0] }
        if low == points.count { return points[points.count - 1] }
        let before = points[low - 1], after = points[low]
        return time.timeIntervalSince(before.time) <= after.time.timeIntervalSince(time) ? before : after
    }

    private var accessibilitySummary: String {
        series.map { entry in
            let values = entry.points.map(\.value)
            let direction = MonitorTrendBuffer.trend(of: Array(values.suffix(2)))
            return "\(entry.name): " + MonitorTrendSummary.text(values: values, direction: direction)
        }
        .joined(separator: "; ")
    }
}
