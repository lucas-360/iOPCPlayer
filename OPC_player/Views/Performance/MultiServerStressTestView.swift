//
//  MultiServerStressTestView.swift
//  OPC_player
//
//  Load test against several servers at once (default 3 minutes)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import Charts
import AppKit
import UniformTypeIdentifiers

struct MultiServerStressTestView: View {
    @Environment(ConnectionPool.self) private var pool
    @State private var manualURL = ""
    @State private var confirmStart = false
    /// Typed as is; parsed into the settings without rewriting the field.
    @State private var nodesText = ""
    @State private var isDropTargeted = false
    @AppStorage("stressTest.chartSeries") private var chartSeries: ChartSeries = .requests

    /// Lives outside the window: closing it doesn't throw the results away.
    private var model: StressTestModel { PerformanceTestCenter.shared.stressTest }

    private static let durations: [TimeInterval] = [60, 120, 180, 300, 600, 900, 1800, 3600, 7200]
    private static let rateLimits = [0, 500, 100, 20, 5]
    private static let samplingIntervals: [Double] = [10, 50, 100, 250, 1000]

    enum ChartSeries: String {
        case requests, notifications
    }

    var body: some View {
        HSplitView {
            setupPanel
                .frame(minWidth: 320, idealWidth: 360, maxWidth: 460)
            resultsPanel
                .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            model.syncTargets(from: pool)
            nodesText = NodeIdList.format(model.settings.readNodeIds)
        }
        .onChange(of: nodesText) { _, text in
            guard !model.isRunning else { return }
            model.settings.readNodeIds = NodeIdList.parse(text)
        }
        .onChange(of: StressTestModel.targetKey(for: pool)) { model.syncTargets(from: pool) }
        // Servers that went away during the run leave the list afterwards.
        .onChange(of: model.phase) { _, phase in
            if case .finished = phase { model.syncTargets(from: pool) }
        }
        .confirmWindowClose {
            guard model.isRunning else { return nil }
            return WindowCloseQuestion(
                title: String(localized: "Stop the stress test?"),
                message: String(localized: "Closing the window ends the run; its sessions would otherwise keep loading the servers unseen. The results stay available when you open the window again."),
                choices: [.init(title: String(localized: "Stop Test and Close"), isDestructive: true) { model.stop() }])
        }
        // Safety net if the window closes without asking (the sessions must
        // not keep loading the servers unseen).
        .onDisappear { model.stop() }
        .confirmationDialog("Start the stress test?", isPresented: $confirmStart, titleVisibility: .visible) {
            Button("Start Test") { model.start() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(model.selectedTargets.count) servers receive \(model.settings.sessionsPerServer * StressWorker.sessionsPerWorker(model.settings)) extra sessions each for \(Self.durationText(model.settings.duration)). Only load servers you are allowed to test, never a running plant without approval.")
        }
        .withToasts()
    }

    // Setup

    private var setupPanel: some View {
        @Bindable var model = model
        return VStack(spacing: 0) {
            Form {
                Section {
                    if model.targets.isEmpty {
                        Text("Connect servers in the main window (⌥⌘K adds another one) or add an address below.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    ForEach($model.targets) { $target in
                        targetRow($target)
                    }
                    HStack {
                        TextField("Address", text: $manualURL, prompt: Text(verbatim: "opc.tcp://host:4840"))
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(addManualTarget)
                        Button("Add", action: addManualTarget)
                            .disabled(manualURL.isEmpty || model.isRunning)
                    }
                } header: {
                    Text("Servers")
                } footer: {
                    Text("Connected servers are tested with their connection settings in additional sessions. Added addresses are remembered and connect without security, anonymously, unless you pick the settings of a connection for them.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Load") {
                    Picker("Duration", selection: $model.settings.duration) {
                        ForEach(durationChoices, id: \.self) { Text(Self.durationText($0)).tag($0) }
                    }
                    // Value next to its stepper, right-aligned like the pickers.
                    LabeledContent("Parallel clients per server") {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            Text(verbatim: "\(model.settings.sessionsPerServer)").monospacedDigit()
                            Stepper("Parallel clients per server", value: $model.settings.sessionsPerServer, in: 1...4)
                                .labelsHidden()
                        }
                    }
                    .help("Each client opens a session for requests and, with Subscription on, a second one for notifications, each on its own thread.")
                    Picker("Requests per session", selection: $model.settings.requestRateLimit) {
                        ForEach(Self.rateLimits, id: \.self) { limit in
                            if limit == 0 {
                                Text("As fast as possible").tag(limit)
                            } else {
                                Text("\(limit) per second").tag(limit)
                            }
                        }
                    }
                }

                Section("Workload") {
                    Toggle("Read values", isOn: $model.settings.readEnabled)
                    if model.settings.readEnabled {
                        LabeledContent("Nodes per request") {
                            HStack(spacing: DesignTokens.Spacing.sm) {
                                Text(verbatim: "\(model.settings.readBatchSize)").monospacedDigit()
                                Stepper("Nodes per request", value: $model.settings.readBatchSize, in: 1...50)
                                    .labelsHidden()
                            }
                        }
                    }
                    Toggle("Browse", isOn: $model.settings.browseEnabled)
                    Toggle("Subscription", isOn: $model.settings.subscriptionEnabled)
                    if model.settings.subscriptionEnabled {
                        LabeledContent("Monitored items per session") {
                            HStack(spacing: DesignTokens.Spacing.sm) {
                                Text(verbatim: "\(model.settings.monitoredItemsPerSession)").monospacedDigit()
                                Stepper("Monitored items per session", value: $model.settings.monitoredItemsPerSession, in: 1...100)
                                    .labelsHidden()
                            }
                        }
                        Picker("Sampling interval", selection: $model.settings.samplingInterval) {
                            ForEach(Self.samplingIntervals, id: \.self) { interval in
                                Text("\(Int(interval)) ms").tag(interval)
                            }
                        }
                    }
                    TextField("Nodes", text: $nodesText, prompt: Text("One NodeId per line"), axis: .vertical)
                        .font(.body.monospaced())
                        .lineLimit(2...8)
                        .help("Nodes read and monitored: one per line, or separated by commas. Drop nodes from the browser here.")
                    if !model.invalidNodeIds.isEmpty {
                        Label("Not a NodeId: \(model.invalidNodeIds.joined(separator: ", "))", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if !model.hasWorkload {
                        Label("Enter at least one node, or enable Browse.", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Button("Add Monitored Items") {
                        addNodes(pool.activeViewModel.monitoredItems.map { $0.nodeId.toString() })
                    }
                    .controlSize(.small)
                    .disabled(pool.activeViewModel.monitoredItems.isEmpty)
                    .help("Adds the nodes of the Data Monitor of the server shown in the main window")
                }
                .onDrop(of: NodeDragPayload.types, isTargeted: $isDropTargeted) { providers in
                    guard !model.isRunning else { return false }
                    return NodeDragPayload.load(providers) { items in
                        addNodes(BrowserTree.uniqued(items)
                            .filter { $0.opcuaNodeClass == .variable }
                            .map { $0.nodeId.toString() })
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
                        Label(model.isStopping ? "Stopping…" : "Stop Test", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .disabled(model.isStopping)
                    .keyboardShortcut(".", modifiers: .command)
                    .help("Stop (⌘.)")
                } else {
                    Button {
                        confirmStart = true
                    } label: {
                        Label("Start Stress Test", systemImage: "bolt.horizontal.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!model.canStart)
                    .keyboardShortcut("r", modifiers: .command)
                    .help("Start (⌘R)")
                }
            }
            .padding(DesignTokens.Spacing.md)
        }
    }

    /// The fixed choices plus a stored value that isn't one of them, so the
    /// picker never shows an empty selection.
    private var durationChoices: [TimeInterval] {
        let current = model.settings.duration
        return Self.durations.contains(current) || current <= 0 ? Self.durations : (Self.durations + [current]).sorted()
    }

    private func targetRow(_ target: Binding<StressTestModel.Target>) -> some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Toggle(isOn: target.isSelected) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: target.wrappedValue.name)
                    Text(verbatim: target.wrappedValue.endpointUrl)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if target.wrappedValue.source == .manual {
                        Group {
                            if let source = target.wrappedValue.settingsFrom {
                                Text("Settings of \(source)")
                            } else {
                                Text("No security, anonymous")
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .toggleStyle(.checkbox)
            Spacer()
            if target.wrappedValue.source == .manual {
                Menu {
                    Button("No Security, Anonymous") { model.useAnonymousSettings(for: target.wrappedValue.id) }
                    let configured = pool.connections.filter { $0.viewModel.hasUsedServerUrl }
                    if !configured.isEmpty {
                        Divider()
                        ForEach(configured) { connection in
                            Button("Settings of \(connection.viewModel.connectionDisplayName)") {
                                model.useSettings(of: connection.viewModel, for: target.wrappedValue.id)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "lock.shield")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Security and user for this address: copied from a connection in the main window")
                Button {
                    model.removeTarget(target.wrappedValue.id)
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .help("Remove")
                .accessibilityLabel("Remove")
            } else {
                Image(systemName: "link")
                    .foregroundStyle(.secondary)
                    .help("Uses the settings of the connection in the main window")
            }
        }
    }

    private func addManualTarget() {
        if model.addManualTarget(manualURL) {
            manualURL = ""
        } else {
            ToastManager.shared.warning(String(localized: "Invalid address"),
                                        message: String(localized: "Enter an opc.tcp:// address that isn't in the list yet."))
        }
    }

    private func addNodes(_ ids: [String]) {
        guard !ids.isEmpty, !model.isRunning else { return }
        nodesText = NodeIdList.format(NodeIdList.appending(ids, to: NodeIdList.parse(nodesText)))
    }

    // Results

    private var resultsPanel: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            statusHeader
            if model.results.isEmpty {
                EmptyStateView(icon: "bolt.horizontal.circle", title: "No Test Run Yet",
                               message: "Choose servers and a workload, then start the test. Requests, latency, errors and notifications are measured per server.")
            } else {
                resultsTable
                    .frame(minHeight: 120, idealHeight: 170)
                throughputChart
                    .frame(minHeight: 160)
                findings
            }
        }
        .padding(DesignTokens.Spacing.lg)
    }

    private var statusHeader: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            // The window title names the test; the header shows only its state.
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                switch model.phase {
                case .idle:
                    Text("Ready")
                        .foregroundStyle(.secondary)
                case .running:
                    if model.isStopping {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            ProgressView().controlSize(.small)
                            Text("Stopping… closing the test sessions")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        let duration = (model.runSettings ?? model.settings).duration
                        Text("Running, \(Self.durationText(max(duration - model.elapsed, 0))) left")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                case .finished(let cancelled):
                    Text(cancelled ? "Stopped after \(Self.durationText(model.elapsed))" : "Finished after \(Self.durationText(model.elapsed))")
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if model.phase != .idle {
                Menu {
                    Button("JSON…") { export(.json) }
                    Button("CSV…") { export(.csv) }
                    Divider()
                    Button("Show Saved Reports") { RunReportStore.showInFinder() }
                } label: {
                    Label(model.isRunning ? "Export Snapshot" : "Export Report", systemImage: "square.and.arrow.up")
                }
                .fixedSize()
                .help("Reports are also saved automatically in Application Support")
            }
        }
        .overlay(alignment: .bottom) {
            if model.isRunning && !model.isStopping {
                ProgressView(value: model.progress)
                    .offset(y: DesignTokens.Spacing.md)
            }
        }
    }

    private var resultsTable: some View {
        Table(model.results) {
            TableColumn("Server") { result in
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: result.label)
                    Text(verbatim: result.endpointUrl)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .width(min: 140, ideal: 180)
            TableColumn("Result") { result in verdictBadge(result.verdict) }
                .width(min: 80, ideal: 90)
            TableColumn("Sessions") { result in
                Text(verbatim: "\(result.sessionsShown)/\(result.sessions)")
                    .monospacedDigit()
                    .help(result.isFinal ? Text("Sessions that were connected during the run")
                                         : Text("Sessions connected right now"))
            }
            .width(min: 56, ideal: 60)
            TableColumn("Requests/s") { result in
                Text(result.requestsPerSecond.formatted(.number.precision(.fractionLength(0)))).monospacedDigit()
            }
            .width(min: 70, ideal: 80)
            // A table builder takes at most ten columns per group.
            Group {
                TableColumn("p50") { (result: StressTestModel.Result) in latencyText(result.latency.percentile(0.5)) }
                    .width(min: 60, ideal: 70)
                TableColumn("p95") { (result: StressTestModel.Result) in
                    latencyText(result.latency.percentile(0.95))
                        .help(Text("Read p95: \(Self.latencyString(result.state.readLatency.percentile(0.95))), browse p95: \(Self.latencyString(result.state.browseLatency.percentile(0.95)))"))
                }
                .width(min: 60, ideal: 70)
                TableColumn("p99") { (result: StressTestModel.Result) in latencyText(result.latency.percentile(0.99)) }
                    .width(min: 60, ideal: 70)
                TableColumn("Max") { (result: StressTestModel.Result) in latencyText(result.latency.maxMs) }
                    .width(min: 60, ideal: 70)
            }
            TableColumn("Errors") { result in
                Text(verbatim: "\(result.state.errors) (\(result.errorRate.formatted(.percent.precision(.fractionLength(1)))))")
                    .monospacedDigit()
                    .foregroundStyle(result.state.errors > 0 ? Color.statusError : .primary)
            }
            .width(min: 80, ideal: 90)
            TableColumn("Notifications/s") { result in
                Text(result.notificationsPerSecond.formatted(.number.precision(.fractionLength(0)))).monospacedDigit()
            }
            .width(min: 80, ideal: 90)
            TableColumn("Drops") { result in
                Text(verbatim: "\(result.state.disconnects)")
                    .monospacedDigit()
                    .foregroundStyle(result.state.disconnects > 0 ? Color.statusError : .primary)
            }
            .width(min: 44, ideal: 50)
        }
    }

    private func verdictBadge(_ verdict: StressTestModel.Verdict) -> some View {
        switch verdict {
        case .running: return Badge(text: "Running", color: .blue, style: .subtle)
        case .passed: return Badge(text: "Passed", color: .green)
        case .degraded: return Badge(text: "Degraded", color: .orange)
        case .failed: return Badge(text: "Failed", color: .red)
        }
    }

    private func latencyText(_ ms: Double) -> some View {
        Text(Self.latencyString(ms))
            .monospacedDigit()
    }

    private static func latencyString(_ ms: Double) -> String {
        ms.formatted(.number.precision(.fractionLength(ms < 10 ? 2 : 0))) + " ms"
    }

    private struct ThroughputPoint: Identifiable {
        let id: String
        let seriesId: UUID
        let server: String
        let second: Int
        let value: Double
        let errors: Int
    }

    /// One point per second up to three minutes, then averaged over wider
    /// steps so long runs don't redraw thousands of marks twice a second.
    /// Errors are summed per step, so a single one never disappears.
    private var throughputPoints: [ThroughputPoint] {
        let completed = max(Int(model.elapsed), 0)
        let step = max(1, Int((Double(completed) / 180).rounded(.up)))
        return model.results.flatMap { result -> [ThroughputPoint] in
            let source = chartSeries == .requests ? result.state.operationsPerSecond : result.state.notificationsPerSecond
            let series = source.prefix(completed)
            let errors = result.state.errorsPerSecond.prefix(completed)
            return stride(from: 0, to: series.count, by: step).map { start in
                let range = start..<min(start + step, series.count)
                let slice = series[range]
                let average = Double(slice.reduce(0, +)) / Double(max(slice.count, 1))
                let errorCount = errors.indices.contains(start) ? errors[range.clamped(to: errors.indices)].reduce(0, +) : 0
                return ThroughputPoint(id: "\(result.id)-\(start)", seriesId: result.id, server: result.label,
                                       second: start, value: average, errors: errorCount)
            }
        }
    }

    private var throughputChart: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack {
                Picker("Series", selection: $chartSeries) {
                    Text("Requests per second").tag(ChartSeries.requests)
                    Text("Notifications per second").tag(ChartSeries.notifications)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                if chartSeries == .requests {
                    Label("Errors", systemImage: "circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.statusError)
                }
            }
            let points = throughputPoints
            Chart {
                ForEach(points) { point in
                    LineMark(x: .value("Second", point.second), y: .value("Value", point.value),
                             series: .value("Target", point.seriesId.uuidString))
                        .foregroundStyle(by: .value("Server", point.server))
                        .interpolationMethod(.monotone)
                }
                if chartSeries == .requests {
                    ForEach(points.filter { $0.errors > 0 }) { point in
                        PointMark(x: .value("Second", point.second), y: .value("Value", point.value))
                            .foregroundStyle(Color.statusError)
                            .symbolSize(30)
                    }
                }
            }
            .chartXAxisLabel(String(localized: "Seconds"))
            .chartYAxisLabel(chartSeries == .requests ? String(localized: "Requests/s") : String(localized: "Notifications/s"))
        }
    }

    @ViewBuilder
    private var findings: some View {
        let notable = model.results.filter { !$0.findings.isEmpty || !$0.state.errorMessages.isEmpty }
        if !notable.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    ForEach(notable) { result in
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                            Text(verbatim: result.label)
                                .font(.callout.weight(.semibold))
                            ForEach(result.findings, id: \.self) { note in
                                Label(note, systemImage: "exclamationmark.triangle")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                            ForEach(result.state.errorMessages.sorted { $0.value > $1.value }.prefix(5), id: \.key) { message, count in
                                Text(verbatim: "\(count)× \(message)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140)
        }
    }

    // Helpers

    static func durationText(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }

    /// Non-modal save panel; the data is taken before it opens.
    private func export(_ format: StressTestModel.ReportFormat) {
        let data = model.report(format)
        let panel = NSSavePanel()
        panel.title = String(localized: "Export Report")
        let stamp = (model.startedAt ?? Date())
            .formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "iOPCPlayer-StressTest-\(stamp)"
        panel.allowedContentTypes = [format == .json ? .json : .commaSeparatedText]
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
