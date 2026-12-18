//
//  PerformanceTestView.swift
//  OPC_player
//
//  Performance window: a read benchmark (N reads in a row) and a long-run
//  monitor that measures latency, errors, notifications and connection drops
//  of a connection for minutes or hours.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import Charts
import AppKit
import UniformTypeIdentifiers

/// Shows the test of the server in the main window. Every connection keeps
/// its own model (PerformanceTestCenter), so switching servers or adding one
/// leaves a running test and its results alone.
struct PerformanceTestView: View {
    @Environment(ConnectionPool.self) private var pool
    @Environment(NavigationState.self) private var navigationState

    var body: some View {
        let connection = pool.active
        let model = PerformanceTestCenter.shared.model(for: connection)
        VStack(spacing: 0) {
            otherRunsBanner(except: connection.id)
            PerformanceTestPanel(model: model, viewModel: connection.viewModel)
                .id(connection.id)
        }
        .confirmWindowClose { closeQuestion() }
        .onChange(of: pool.connections.map(\.id)) { _, ids in
            PerformanceTestCenter.shared.prune(keeping: Set(ids))
        }
        .withToasts()
    }

    @ViewBuilder
    private func otherRunsBanner(except id: UUID) -> some View {
        let others = PerformanceTestCenter.shared.runningModels(in: pool, except: id)
        if !others.isEmpty {
            VStack(spacing: DesignTokens.Spacing.xxs) {
                ForEach(others, id: \.0.id) { connection, model in
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Image(systemName: "speedometer")
                            .foregroundStyle(Color.accentColor)
                        Text("Also measuring \(connection.viewModel.connectionDisplayName) for \(Self.durationText(model.elapsed))")
                            .lineLimit(1)
                        Spacer()
                        Button("Show") {
                            pool.activate(connection.id, navigationState: navigationState)
                        }
                        .controlSize(.small)
                        .help("Shows this server in the main window and here")
                    }
                    .font(.callout)
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, DesignTokens.Spacing.sm)
            .background(Color.accentColor.opacity(0.08))
        }
    }

    private func closeQuestion() -> WindowCloseQuestion? {
        let running = PerformanceTestCenter.shared.runningModels(in: pool)
        guard !running.isEmpty else { return nil }
        return WindowCloseQuestion(
            title: String(localized: "A performance test is running"),
            message: String(localized: "It keeps measuring in the background if you close the window; reopen the window from the Window menu to see it. Stopping ends the measurement and keeps the results."),
            choices: [
                .init(title: String(localized: "Keep Running")) {},
                .init(title: String(localized: "Stop Test"), isDestructive: true) {
                    for (_, model) in running { model.stop() }
                }
            ])
    }

    static func durationText(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }

    static func intervalText(_ seconds: TimeInterval) -> String {
        seconds < 1 ? String(localized: "\(Int(seconds * 1000)) ms") : String(localized: "\(Int(seconds)) s")
    }
}

extension PerformanceTestView {
    /// Column counts tried for `count` figures, widest first: one row, two
    /// even rows, three rows. Avoids a lone figure in the last row.
    nonisolated static func statColumnCounts(for count: Int) -> [Int] {
        guard count > 0 else { return [1] }
        var counts: [Int] = []
        for rows in 1...3 {
            let columns = (count + rows - 1) / rows
            if !counts.contains(columns) { counts.append(columns) }
        }
        return counts
    }
}

/// Setup and results of one connection's model.
private struct PerformanceTestPanel: View {
    let model: PerformanceTestModel
    let viewModel: MainViewModel
    /// Typed as is; parsed into the settings without rewriting the field.
    @State private var nodesText = ""
    @State private var isDropTargeted = false
    @AppStorage(PerformanceNotifier.preferenceKey) private var notifyOnEnd = true

    private static let durations: [TimeInterval] = [300, 900, 1800, 3600, 7200, 14400, 28800, 86400, 0]
    private static let intervals: [TimeInterval] = [0.5, 1, 2, 5, 10, 30, 60]

    var body: some View {
        HSplitView {
            setupPanel
                .frame(minWidth: 300, idealWidth: 340, maxWidth: 420)
            resultsPanel
                .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            model.reloadSettings()
            nodesText = NodeIdList.format(model.settings.nodeIds)
        }
        .onChange(of: nodesText) { _, text in
            guard !model.isRunning else { return }
            model.settings.nodeIds = NodeIdList.parse(text)
        }
    }

    // Setup

    private var setupPanel: some View {
        @Bindable var model = model
        return VStack(spacing: 0) {
            Form {
                Section("Test") {
                    Picker("Mode", selection: $model.settings.mode) {
                        Text("Read benchmark").tag(PerformanceTestModel.Mode.benchmark)
                        Text("Long-run monitor").tag(PerformanceTestModel.Mode.longRun)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Text(model.settings.mode == .benchmark
                         ? "Reads the nodes as fast as the server answers and reports the latency of every read."
                         : "Reads the nodes at a fixed interval for a long time and records latency, errors, notifications and every connection drop or reconnect.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("How it measures") {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                        if model.settings.mode == .benchmark {
                            measureNote("The benchmark opens one extra session with the settings of this connection and reads on its own thread, one Read request for all listed nodes after the other, without a pause.")
                            measureNote("Latency is taken right around each blocking Read call on that thread: network plus server. Nothing of the app waits in front of the request: not the working connection's event loop, not the user interface.")
                            measureNote("Reported: p50, p95 and maximum latency, throughput (reads per second) and every read in the chart. A read that gets no answer, or an answer with a Bad status, counts as an error; Uncertain values are listed but are no error.")
                        } else {
                            measureNote("Every interval, one Read request for all listed nodes on this connection (the session you work with, no extra session). A timeout, a rejected request or a Bad status counts as an error.")
                            measureNote("Latency is what the app experiences on this connection: network and server plus the wait for the connection's event loop (up to about 20 ms) and the app's own scheduling. For the server alone, use the read benchmark.")
                            measureNote("In parallel the connection is watched: every drop, reconnect attempt and restored session is recorded with its time, and the notifications arriving through your subscriptions are counted.")
                            measureNote("Availability = time with a working session ÷ run time. Time the Mac sleeps doesn't count, drops caused by sleep are listed separately, and intervals missed during a hang are skipped, not caught up.")
                        }
                    }
                }

                Section {
                    // The section header names the field; the label stays for VoiceOver.
                    TextField("Nodes", text: $nodesText, prompt: Text("One NodeId per line"), axis: .vertical)
                        .labelsHidden()
                        .font(.body.monospaced())
                        .lineLimit(2...8)
                        .help("Nodes read in one request: one per line, or separated by commas. Drop nodes from the browser here.")
                    if !model.invalidNodeIds.isEmpty {
                        Label("Not a NodeId: \(model.invalidNodeIds.joined(separator: ", "))", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    HStack {
                        Button("Add Selected Node") { addNodes([selectedVariableId].compactMap { $0 }) }
                            .disabled(selectedVariableId == nil)
                            .help("Adds the variable selected in the main window's browser")
                        Button("Add Monitored Items") {
                            addNodes(viewModel.monitoredItems.map { $0.nodeId.toString() })
                        }
                        .disabled(viewModel.monitoredItems.isEmpty)
                        .help("Adds the nodes of the Data Monitor")
                    }
                    .controlSize(.small)
                } header: {
                    Text("Nodes")
                }
                .onDrop(of: NodeDragPayload.types, isTargeted: $isDropTargeted) { providers in
                    guard !model.isRunning else { return false }
                    return NodeDragPayload.load(providers) { items in
                        addNodes(BrowserTree.uniqued(items)
                            .filter { $0.opcuaNodeClass == .variable }
                            .map { $0.nodeId.toString() })
                    }
                }

                if model.settings.mode == .benchmark {
                    Section("Benchmark") {
                        // Value next to its stepper, right-aligned like the pickers.
                        LabeledContent("Reads") {
                            HStack(spacing: DesignTokens.Spacing.sm) {
                                Text(verbatim: "\(model.settings.iterations)").monospacedDigit()
                                Stepper("Reads", value: $model.settings.iterations, in: 10...5000, step: 10)
                                    .labelsHidden()
                            }
                        }
                    }
                } else {
                    Section("Long run") {
                        Picker("Duration", selection: $model.settings.duration) {
                            ForEach(Self.durations, id: \.self) { duration in
                                if duration == 0 {
                                    Text("Until stopped").tag(duration)
                                } else {
                                    Text(PerformanceTestView.durationText(duration)).tag(duration)
                                }
                            }
                        }
                        Picker("Interval", selection: $model.settings.interval) {
                            ForEach(Self.intervals, id: \.self) { interval in
                                Text(PerformanceTestView.intervalText(interval)).tag(interval)
                            }
                        }
                        Toggle("Notify when the run ends in the background", isOn: $notifyOnEnd)
                            .help("Posts a macOS notification when the run finishes or ends on an error while iOPCPlayer is not in front")
                            .onChange(of: notifyOnEnd) { _, enabled in
                                if enabled { Task { await PerformanceNotifier.requestAuthorizationIfNeeded() } }
                            }
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(model.isRunning)
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.lg)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
                        .padding(DesignTokens.Spacing.sm)
                        .allowsHitTesting(false)
                }
            }

            Divider()
            HStack {
                if model.isRunning {
                    Button(role: .destructive) {
                        model.stop()
                    } label: {
                        Label(model.isStopping ? "Stopping…" : "Stop", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .disabled(model.isStopping)
                    .keyboardShortcut(".", modifiers: .command)
                    .help("Stop (⌘.)")
                } else {
                    Button {
                        model.start()
                    } label: {
                        Label(model.settings.mode == .benchmark ? "Run Read Benchmark" : "Start Long-Run Monitor",
                              systemImage: "speedometer")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!model.canStart)
                    .keyboardShortcut("r", modifiers: .command)
                    .help(viewModel.isConnected ? Text("Start on the connection shown in the main window (⌘R)")
                                                : Text("Connect to a server first"))
                }
            }
            .padding(DesignTokens.Spacing.md)
        }
    }

    private var selectedVariableId: String? {
        guard let node = viewModel.selectedNode, node.nodeClass == .variable else { return nil }
        return node.nodeId.toString()
    }

    private func addNodes(_ ids: [String]) {
        guard !ids.isEmpty, !model.isRunning else { return }
        nodesText = NodeIdList.format(NodeIdList.appending(ids, to: NodeIdList.parse(nodesText)))
    }

    // Results

    private var resultsPanel: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            header
            if let errorText = model.errorText {
                Label(errorText, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(Color.statusError)
                    .textSelection(.enabled)
            }
            if model.stats.attempts == 0 && !model.isRunning {
                if model.phase == .idle {
                    EmptyStateView(icon: "speedometer", title: "No Run Yet",
                                   message: "Choose the nodes and a mode, then start. The long-run monitor keeps measuring while you work in the main window, switch servers or close this window.")
                }
            } else {
                statsGrid
                PerformanceChart(points: chartPoints, lostOffsets: lostOffsets,
                                 mean: model.stats.histogram.total > 0 ? model.stats.histogram.meanMs : nil,
                                 isBenchmark: model.displayMode == .benchmark)
                    .equatable()
                    .frame(minHeight: 160)
                if !model.events.isEmpty || !model.stats.lastErrors.isEmpty {
                    eventList
                }
            }
            Spacer(minLength: 0)
        }
        .padding(DesignTokens.Spacing.lg)
    }

    /// The window title names the test, so the header leads with the server.
    /// In a narrow window the state moves below the name and the export menu
    /// shows only its symbol, instead of the name wrapping over three lines.
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            headerRow(compact: false)
            headerRow(compact: true)
        }
        .overlay(alignment: .bottom) {
            if let progress = model.progress {
                ProgressView(value: progress)
                    .offset(y: DesignTokens.Spacing.md)
            } else if model.isRunning {
                ProgressView()
                    .progressViewStyle(.linear)
                    .offset(y: DesignTokens.Spacing.md)
            }
        }
    }

    private var serverName: String {
        model.runInfo?.serverName ?? viewModel.connectionDisplayName
    }

    private func headerRow(compact: Bool) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(verbatim: serverName)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(serverName)
                if compact {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) { phaseInfo }
                } else {
                    HStack(spacing: DesignTokens.Spacing.sm) { phaseInfo }
                }
            }
            Spacer(minLength: DesignTokens.Spacing.sm)
            if model.phase != .idle {
                Menu {
                    Button("JSON…") { export(csv: false) }
                    Button("CSV…") { export(csv: true) }
                    Divider()
                    Button("Show Saved Reports") { RunReportStore.showInFinder() }
                } label: {
                    if compact {
                        Label(model.isRunning ? "Export Snapshot" : "Export Report", systemImage: "square.and.arrow.up")
                            .labelStyle(.iconOnly)
                    } else {
                        Label(model.isRunning ? "Export Snapshot" : "Export Report", systemImage: "square.and.arrow.up")
                    }
                }
                .fixedSize()
                .help("Reports are also saved automatically in Application Support")
            }
        }
    }

    @ViewBuilder
    private var phaseInfo: some View {
        switch model.phase {
        case .idle:
            EmptyView()
        case .running:
            if model.isStopping {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    ProgressView().controlSize(.small)
                    Text("Stopping…").foregroundStyle(.secondary)
                }
            } else {
                Text("Running for \(PerformanceTestView.durationText(model.elapsed))")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        case .finished:
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text(endText)
                    .foregroundStyle(.secondary)
                verdictBadge
            }
        }
    }

    private var endText: String {
        let duration = PerformanceTestView.durationText(model.elapsed)
        switch model.endReason ?? .completed {
        case .completed: return String(localized: "Finished after \(duration)")
        case .stopped: return String(localized: "Stopped after \(duration)")
        case .disconnected: return String(localized: "Ended after \(duration): disconnected")
        case .serverChanged: return String(localized: "Ended after \(duration): other server")
        case .sessionFailed: return String(localized: "Ended after \(duration): session failed")
        }
    }

    @ViewBuilder
    private var verdictBadge: some View {
        switch model.verdict {
        case .running: EmptyView()
        case .stable: Badge(text: "Stable", color: .green)
        case .degraded: Badge(text: "Degraded", color: .orange)
        case .unstable: Badge(text: "Unstable", color: .red)
        }
    }

    private struct Stat: Identifiable {
        let id: String
        let title: LocalizedStringKey
        let value: String
        let color: Color
        var help: String?
    }

    /// Wraps into more rows instead of squeezing eight figures into one.
    @ViewBuilder
    private var statsGrid: some View {
        let counts = PerformanceTestView.statColumnCounts(for: stats.count)
        ViewThatFits(in: .horizontal) {
            statsGrid(columns: counts[0])
            if counts.count > 1 { statsGrid(columns: counts[1]) }
            if counts.count > 2 { statsGrid(columns: counts[2]) }
        }
    }

    private func statsGrid(columns: Int) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 96), spacing: DesignTokens.Spacing.md), count: columns),
                  spacing: DesignTokens.Spacing.sm) {
            ForEach(stats) { stat in
                VStack(spacing: 2) {
                    Text(verbatim: stat.value)
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(stat.color)
                    Text(stat.title)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity)
                .help(stat.help ?? "")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(stat.title))
                .accessibilityValue(Text(verbatim: stat.value))
            }
        }
    }

    private var stats: [Stat] {
        let s = model.stats
        let h = s.histogram
        let failed = s.errors + s.badReads
        let breakdown = String(localized: "No answer: \(s.errors), Bad status: \(s.badReads), Uncertain: \(s.uncertainReads)")
        var list = [
            Stat(id: "p50", title: "p50", value: latency(h.percentile(0.5)), color: .green),
            Stat(id: "p95", title: "p95", value: latency(h.percentile(0.95)), color: .blue),
            Stat(id: "max", title: "Max", value: latency(h.maxMs), color: .orange),
            Stat(id: "requests", title: "Requests", value: s.attempts.formatted(), color: .secondary),
            Stat(id: "errors", title: "Errors",
                 value: "\(failed) (\(s.errorRate.formatted(.percent.precision(.fractionLength(1)))))",
                 color: failed > 0 ? Color.statusError : .secondary, help: breakdown)
        ]
        if model.displayMode == .longRun {
            list += [
                Stat(id: "drops", title: "Drops", value: "\(model.drops)",
                     color: model.drops > 0 ? Color.statusError : .secondary,
                     help: model.sleepDrops > 0 ? String(localized: "\(model.sleepDrops) more while the Mac slept") : nil),
                Stat(id: "availability", title: "Availability",
                     value: model.availability.formatted(.percent.precision(.fractionLength(2))),
                     color: model.availability < 0.999 ? .orange : .green),
                Stat(id: "notifications", title: "Notifications/s",
                     value: model.notificationsPerSecond.formatted(.number.precision(.fractionLength(1))), color: .purple)
            ]
            if model.missedIntervals > 0 {
                list.append(Stat(id: "missed", title: "Missed", value: "\(model.missedIntervals)", color: .orange,
                                 help: String(localized: "Intervals skipped because a read took longer than the interval")))
            }
        } else {
            list.append(Stat(id: "throughput", title: "Throughput",
                             value: String(localized: "\(model.requestsPerSecond.formatted(.number.precision(.fractionLength(0)))) /s"),
                             color: .purple))
        }
        return list
    }

    private var chartPoints: [PerformanceRunStats.ChartPoint] {
        model.displayMode == .benchmark
            ? PerformanceRunStats.chartPoints(samples: model.stats.samples)
            : model.stats.bucketChartPoints()
    }

    private var lostOffsets: [Double] {
        guard model.displayMode == .longRun else { return [] }
        return model.events.filter { $0.kind == .lost }.map { $0.offset / 60 }
    }

    private var eventList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                ForEach(model.events.suffix(50).reversed()) { event in
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Image(systemName: icon(for: event.kind))
                            .foregroundStyle(color(for: event.kind))
                            .frame(width: 14)
                        Text(event.time, format: .dateTime.hour().minute().second())
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Text(verbatim: event.message)
                            .lineLimit(1)
                        if let detail = event.detail, !detail.isEmpty {
                            Text(verbatim: detail)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .font(.caption)
                }
                ForEach(model.stats.lastErrors.sorted { $0.value > $1.value }.prefix(5), id: \.key) { message, count in
                    Text(verbatim: "\(count)× \(message)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 150)
    }

    private func icon(for kind: PerformanceTestModel.EventKind) -> String {
        switch kind {
        case .lost, .lostDuringSleep: return "bolt.slash"
        case .reconnecting: return "arrow.triangle.2.circlepath"
        case .restored: return "checkmark.circle"
        case .connected: return "bolt"
        case .disconnectedByUser, .serverChanged: return "stop.circle"
        case .macSleep: return "moon.zzz"
        case .macWake: return "sun.max"
        }
    }

    private func color(for kind: PerformanceTestModel.EventKind) -> Color {
        switch kind {
        case .lost: return Color.statusError
        case .reconnecting, .lostDuringSleep: return .orange
        case .restored, .connected: return .green
        case .disconnectedByUser, .serverChanged, .macSleep, .macWake: return .secondary
        }
    }

    // Helpers

    private func measureNote(_ text: LocalizedStringKey) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "circle.fill")
                .font(.system(size: 4))
                .padding(.top, 6)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func latency(_ ms: Double) -> String {
        String(localized: "\(ms.formatted(.number.precision(.fractionLength(ms < 10 ? 2 : 0)))) ms")
    }

    /// Non-modal save panel: a modal one would hold up the main actor and
    /// with it a running long-run's reads.
    private func export(csv: Bool) {
        let data = model.report(csv: csv)
        let panel = NSSavePanel()
        panel.title = String(localized: "Export Report")
        let stamp = (model.startedAt ?? Date())
            .formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "iOPCPlayer-Performance-\(stamp)"
        panel.allowedContentTypes = [csv ? .commaSeparatedText : .json]
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try data.write(to: url, options: .atomic)
                ToastManager.shared.success(String(localized: "Report exported"), message: url.lastPathComponent)
            } catch {
                ToastManager.shared.error(String(localized: "Export failed"), message: error.localizedDescription)
            }
        }
    }
}

/// Only redrawn when its data changes, not on every tick of the run time.
private struct PerformanceChart: View, Equatable {
    let points: [PerformanceRunStats.ChartPoint]
    let lostOffsets: [Double]
    let mean: Double?
    let isBenchmark: Bool

    var body: some View {
        let answered = points.filter { $0.p50 != nil }
        let smooth = answered.count < 200
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text(isBenchmark ? "Latency per read (ms), errors marked orange" : "Latency per interval (ms), drops marked red")
                .font(.headline)
            Chart {
                ForEach(answered) { point in
                    // Benchmark points of single reads have no spread to show.
                    if let p95 = point.p95, !isBenchmark || p95 != point.p50 {
                        AreaMark(x: .value("X", point.x), y: .value("p95", p95))
                            .foregroundStyle(Color.accentColor.opacity(0.15))
                    }
                    if let p50 = point.p50 {
                        LineMark(x: .value("X", point.x), y: .value("p50", p50))
                            .foregroundStyle(Color.accentColor)
                            .interpolationMethod(smooth ? .monotone : .linear)
                    }
                }
                ForEach(points.filter { $0.errors > 0 }) { point in
                    PointMark(x: .value("X", point.x), y: .value("Error", point.p50 ?? 0))
                        .foregroundStyle(.orange)
                        .symbolSize(40)
                }
                ForEach(Array(lostOffsets.enumerated()), id: \.offset) { _, minute in
                    RuleMark(x: .value("X", minute))
                        .foregroundStyle(Color.statusError)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }
                if let mean {
                    RuleMark(y: .value("Mean", mean))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                        .foregroundStyle(.secondary)
                }
            }
            .chartXAxisLabel(isBenchmark ? String(localized: "Read") : String(localized: "Minutes"))
            .chartYAxisLabel(String(localized: "ms"))
        }
    }
}
