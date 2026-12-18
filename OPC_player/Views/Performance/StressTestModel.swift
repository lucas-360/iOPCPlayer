//
//  StressTestModel.swift
//  OPC_player
//
//  State of the multi-server stress test: targets, settings, live results
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Observation
import os

@MainActor
@Observable
final class StressTestModel {
    struct Target: Identifiable {
        enum Source: Equatable {
            case connection(UUID)
            case manual
        }

        let id = UUID()
        var name: String
        var endpointUrl: String
        var configuration: OPCUAClientConfiguration
        let source: Source
        var isSelected = true
        /// Manual target using the settings of a connection (its name).
        var settingsFrom: String?
    }

    /// What `syncTargets` needs to know about one pool connection.
    struct PoolEntry {
        let id: UUID
        let isConnected: Bool
        let name: String
        let endpointUrl: String
        let configuration: OPCUAClientConfiguration
    }

    enum Verdict {
        case running, passed, degraded, failed
    }

    struct Result: Identifiable {
        let id: UUID
        let name: String
        /// Unique among the results (name, plus host:port when names repeat).
        let label: String
        let endpointUrl: String
        let state: StressTargetCollector.State
        let sessions: Int
        let subscriptionEnabled: Bool
        let elapsed: TimeInterval
        let isFinal: Bool

        var latency: LatencyHistogram {
            var merged = state.readLatency
            merged.merge(state.browseLatency)
            return merged
        }

        var requestsPerSecond: Double { elapsed > 0 ? Double(state.operations) / elapsed : 0 }
        var notificationsPerSecond: Double { elapsed > 0 ? Double(state.notifications) / elapsed : 0 }
        /// Live: sessions up now. Final: sessions that were up at some point.
        var sessionsShown: Int { isFinal ? state.sessionsConnected : state.sessionsUp }

        /// Failed requests in relation to all attempts.
        var errorRate: Double {
            let attempts = state.operations + state.errors
            return attempts > 0 ? Double(state.errors) / Double(attempts) : 0
        }

        var verdict: Verdict {
            if state.sessionsConnected == 0 && (isFinal || state.sessionsFailed >= sessions) { return .failed }
            if errorRate > 0.05 { return .failed }
            guard isFinal else { return .running }
            if errorRate > 0.005 || state.disconnects > 0 || state.sessionsFailed > 0 || state.sessionsLate > 0
                || state.badResults > 0 || state.subscriptionFailures > 0 {
                return .degraded
            }
            return .passed
        }

        /// Plain-language reasons behind a degraded or failed verdict.
        var findings: [String] {
            var notes: [String] = []
            if state.sessionsFailed > 0 {
                notes.append(String(localized: "\(state.sessionsFailed) of \(sessions) sessions could not connect."))
            }
            if state.sessionsLate > 0 {
                notes.append(String(localized: "\(state.sessionsLate) sessions connected only after retrying."))
            }
            if state.disconnects > 0 {
                notes.append(String(localized: "The connection dropped \(state.disconnects) times (\(state.reconnects) reconnects)."))
            }
            if state.errors > 0 {
                let rate = errorRate.formatted(.percent.precision(.fractionLength(1)))
                notes.append(String(localized: "\(state.errors) requests failed (\(rate))."))
            }
            if state.badResults > 0 {
                notes.append(String(localized: "\(state.badResults) values came back with a Bad status (check the node list)."))
            }
            if state.subscriptionFailures > 0 {
                notes.append(String(localized: "The server refused \(state.subscriptionFailures) subscriptions or monitored items."))
            }
            if isFinal, subscriptionEnabled, state.sessionsConnected > 0, state.notifications == 0 {
                notes.append(String(localized: "No notifications arrived (the monitored values may not change)."))
            }
            return notes
        }
    }

    enum Phase: Equatable {
        case idle
        case running
        case finished(cancelled: Bool)
    }

    private static let settingsKey = "stressTest.settings"
    private static let manualTargetsKey = "stressTest.manualTargets"
    private static let logger = Logger(subsystem: "com.LucasAapps.iOPCPlayer", category: "performance")

    var settings: StressTestSettings {
        didSet {
            if let data = try? JSONEncoder().encode(settings) {
                defaults.set(data, forKey: Self.settingsKey)
            }
        }
    }

    var targets: [Target] = [] {
        didSet { saveManualTargets() }
    }
    private(set) var phase: Phase = .idle
    private(set) var results: [Result] = []
    private(set) var elapsed: TimeInterval = 0
    private(set) var startedAt: Date?
    /// Settings of the shown results (the form may hold the next run's).
    private(set) var runSettings: StressTestSettings?
    /// Stop requested; the sessions are closing.
    private(set) var isStopping = false

    /// Changes whenever a pool connection comes, goes or points elsewhere.
    static func targetKey(for pool: ConnectionPool) -> [String] {
        pool.connections.map { connection in
            let viewModel = connection.viewModel
            return "\(connection.id)|\(viewModel.isConnected)|\(viewModel.opcuaService.endpointUrl ?? viewModel.serverUrl)"
        }
    }

    @ObservationIgnored private var control: StressRunControl?
    @ObservationIgnored private var collectors: [(target: Target, label: String, collector: StressTargetCollector)] = []
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var totalWorkers = 0
    @ObservationIgnored private let activity = ActivityAssertion()
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let savesReports: Bool
    /// Keeps the report file of this run apart from other runs.
    @ObservationIgnored private var runID = UUID()
    private static let autosaveInterval: Duration = .seconds(60)

    /// `defaults`: where settings and manual targets are kept (tests pass
    /// their own); tests also turn off the saved reports.
    init(defaults: UserDefaults = .standard, savesReports: Bool = true) {
        self.defaults = defaults
        self.savesReports = savesReports
        settings = Self.loadSettings(from: defaults)
        targets = Self.loadManualTargets(from: defaults)
    }

    private static func loadSettings(from defaults: UserDefaults) -> StressTestSettings {
        guard let data = defaults.data(forKey: settingsKey) else { return StressTestSettings() }
        do {
            return try JSONDecoder().decode(StressTestSettings.self, from: data)
        } catch {
            logger.error("Stress test settings not readable: \(error.localizedDescription, privacy: .public)")
            defaults.set(data, forKey: settingsKey + ".unreadable")
            return StressTestSettings()
        }
    }

    var isRunning: Bool { phase == .running }
    var selectedTargets: [Target] { targets.filter(\.isSelected) }
    /// Reads and subscriptions need at least one valid node; browse doesn't.
    var hasWorkload: Bool {
        settings.browseEnabled || ((settings.readEnabled || settings.subscriptionEnabled) && !validNodeIds.isEmpty)
    }
    var validNodeIds: [String] { settings.readNodeIds.filter { OPCUANodeId.parse($0) != nil } }
    var invalidNodeIds: [String] { settings.readNodeIds.filter { OPCUANodeId.parse($0) == nil } }
    var canStart: Bool { !isRunning && !selectedTargets.isEmpty && hasWorkload }
    var progress: Double {
        let duration = (runSettings ?? settings).duration
        return duration > 0 ? min(elapsed / duration, 1) : 0
    }

    // Targets

    /// Connected servers of the pool become targets (with their connection
    /// settings); disconnected ones drop out while no test runs.
    func syncTargets(from pool: ConnectionPool) {
        guard !isRunning else { return }
        let entries = pool.connections.map { connection in
            let viewModel = connection.viewModel
            return PoolEntry(id: connection.id, isConnected: viewModel.isConnected,
                             name: viewModel.connectionDisplayName,
                             endpointUrl: viewModel.opcuaService.endpointUrl ?? viewModel.serverUrl,
                             configuration: viewModel.configuration)
        }
        targets = Self.synced(targets, with: entries)
    }

    static func synced(_ targets: [Target], with entries: [PoolEntry]) -> [Target] {
        let connected = entries.filter(\.isConnected)
        var result = targets.filter { target in
            guard case .connection(let id) = target.source else { return true }
            return connected.contains { $0.id == id }
        }
        for entry in connected {
            if let index = result.firstIndex(where: { $0.source == .connection(entry.id) }) {
                result[index].name = entry.name
                result[index].endpointUrl = entry.endpointUrl
                result[index].configuration = entry.configuration
            } else {
                result.append(Target(name: entry.name, endpointUrl: entry.endpointUrl,
                                     configuration: entry.configuration, source: .connection(entry.id)))
            }
        }
        return result
    }

    /// Address without a connection: tested without security, anonymously,
    /// until it takes the settings of a connection.
    @discardableResult
    func addManualTarget(_ raw: String, isSelected: Bool = true) -> Bool {
        let url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Same rules as the connection dialog (scheme, host, no shell characters).
        guard (try? OPCUAService.validateEndpointUrl(url)) != nil,
              !targets.contains(where: { $0.endpointUrl == url && $0.source == .manual }) else { return false }
        targets.append(Target(name: MainViewModel.hostLabel(for: url), endpointUrl: url,
                              configuration: Self.anonymousConfiguration(), source: .manual, isSelected: isSelected))
        return true
    }

    /// Security, certificates and user of a connection for a manual target
    /// (its own address stays). Not stored: credentials stay in the session.
    func useSettings(of viewModel: MainViewModel, for targetID: UUID) {
        guard !isRunning, let index = targets.firstIndex(where: { $0.id == targetID }),
              targets[index].source == .manual else { return }
        targets[index].configuration = viewModel.configuration
        targets[index].settingsFrom = viewModel.connectionDisplayName
    }

    func useAnonymousSettings(for targetID: UUID) {
        guard !isRunning, let index = targets.firstIndex(where: { $0.id == targetID }),
              targets[index].source == .manual else { return }
        targets[index].configuration = Self.anonymousConfiguration()
        targets[index].settingsFrom = nil
    }

    func removeTarget(_ id: UUID) {
        guard !isRunning else { return }
        targets.removeAll { $0.id == id }
    }

    private static func anonymousConfiguration() -> OPCUAClientConfiguration {
        var configuration = MainViewModel.defaultConfiguration()
        configuration.securityMode = .none
        configuration.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        configuration.authType = .anonymous
        return configuration
    }

    private struct StoredTarget: Codable {
        let endpointUrl: String
        let isSelected: Bool
    }

    /// Only address and selection: no security settings or credentials.
    private func saveManualTargets() {
        let stored = targets.filter { $0.source == .manual }
            .map { StoredTarget(endpointUrl: $0.endpointUrl, isSelected: $0.isSelected) }
        if let data = try? JSONEncoder().encode(stored) {
            defaults.set(data, forKey: Self.manualTargetsKey)
        }
    }

    private static func loadManualTargets(from defaults: UserDefaults) -> [Target] {
        guard let data = defaults.data(forKey: manualTargetsKey),
              let stored = try? JSONDecoder().decode([StoredTarget].self, from: data) else { return [] }
        return stored.compactMap { entry in
            guard (try? OPCUAService.validateEndpointUrl(entry.endpointUrl)) != nil else { return nil }
            return Target(name: MainViewModel.hostLabel(for: entry.endpointUrl), endpointUrl: entry.endpointUrl,
                          configuration: anonymousConfiguration(), source: .manual, isSelected: entry.isSelected)
        }
    }

    /// Names as shown in chart, table and report: the server name, plus
    /// host:port when several targets share it, plus "#n" if even that repeats.
    static func uniqueLabels(_ targets: [(name: String, endpointUrl: String)]) -> [String] {
        let firstPass = targets.map { target in
            targets.count { $0.name == target.name } > 1
                ? "\(target.name) (\(MainViewModel.hostLabel(for: target.endpointUrl)))"
                : target.name
        }
        var seen: [String: Int] = [:]
        return firstPass.map { label in
            guard firstPass.count(where: { $0 == label }) > 1 else { return label }
            seen[label, default: 0] += 1
            return "\(label) #\(seen[label] ?? 1)"
        }
    }

    /// Test sessions are closed by the server one minute after the app
    /// vanishes (quit, crash), not after the connection's 20 minutes; and a
    /// stop never waits longer than 10 s for a hanging request.
    static func testSessionConfiguration(_ configuration: OPCUAClientConfiguration) -> OPCUAClientConfiguration {
        var configuration = configuration
        configuration.sessionTimeout = min(configuration.sessionTimeout, 60_000)
        configuration.requestTimeout = min(configuration.requestTimeout, 10_000)
        return configuration
    }

    // Run

    func start() {
        guard canStart else { return }
        let settings = self.settings
        let seconds = Int(settings.duration.rounded(.up))
        let control = StressRunControl(duration: settings.duration)
        let selected = selectedTargets
        let labels = Self.uniqueLabels(selected.map { ($0.name, $0.endpointUrl) })
        self.control = control
        runSettings = settings
        collectors = zip(selected, labels).map { ($0, $1, StressTargetCollector(seconds: seconds)) }
        totalWorkers = collectors.count * settings.sessionsPerServer * StressWorker.sessionsPerWorker(settings)
        startedAt = control.startDate
        runID = UUID()
        elapsed = 0
        isStopping = false
        phase = .running
        activity.begin(reason: String(localized: "OPC UA stress test"))
        for (targetIndex, entry) in collectors.enumerated() {
            for session in 0..<settings.sessionsPerServer {
                // Converted here: the client configuration is built on the main actor.
                let config = StressClientConfig(config: Self.testSessionConfiguration(entry.target.configuration).toObjC())
                StressWorker.start(endpointUrl: entry.target.endpointUrl, config: config, settings: settings,
                                   collector: entry.collector, control: control,
                                   name: "com.opcplayer.stress.\(targetIndex).\(session)")
            }
        }
        refresh()
        pollTask = Task { [weak self] in
            let clock = ContinuousClock()
            var lastSave = clock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, self.control === control else { return }
                self.refresh()
                if control.finishedWorkers >= self.totalWorkers {
                    self.finish()
                    return
                }
                // Runs last up to 2 h: a crash or force quit keeps what was
                // measured until the last minute (finish() rewrites the file).
                if clock.now - lastSave >= Self.autosaveInterval {
                    lastSave = clock.now
                    self.saveReport()
                }
            }
        }
    }

    /// Workers stop after their current request and close their sessions.
    func stop() {
        guard isRunning, let control else { return }
        control.cancel()
        isStopping = true
        refresh()
    }

    /// App quit: stop, give the sessions up to 2 s to close on the servers
    /// (the short session timeout covers the rest) and keep the report.
    func stopForTermination() {
        guard isRunning, let control else { return }
        control.cancel()
        let deadline = Date().addingTimeInterval(2)
        while control.finishedWorkers < totalWorkers, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        // Finished before saving, so the report isn't marked as running.
        pollTask?.cancel()
        finish(synchronously: true)
    }

    private func refresh() {
        guard let control else { return }
        let run = runSettings ?? settings
        let isFinal = control.finishedWorkers >= totalWorkers
        elapsed = control.measuredSeconds
        results = collectors.map { entry in
            Result(id: entry.target.id, name: entry.target.name, label: entry.label,
                   endpointUrl: entry.target.endpointUrl, state: entry.collector.snapshot(),
                   sessions: run.sessionsPerServer * StressWorker.sessionsPerWorker(run),
                   subscriptionEnabled: run.subscriptionEnabled,
                   elapsed: max(elapsed, 0.001), isFinal: isFinal)
        }
    }

    private func finish(synchronously: Bool = false) {
        let cancelled = control?.isCancelled ?? false
        refresh()
        phase = .finished(cancelled: cancelled)
        isStopping = false
        pollTask = nil
        control = nil
        activity.end()
        saveReport(synchronously: synchronously)
    }

    private func saveReport(synchronously: Bool = false) {
        guard savesReports, let startedAt else { return }
        RunReportStore.save(report(.json), kind: "StressTest", startedAt: startedAt, runID: runID,
                            synchronously: synchronously)
    }

    // Report

    enum ReportFormat { case json, csv }

    func report(_ format: ReportFormat) -> Data {
        let run = runSettings ?? settings
        switch format {
        case .json:
            let rows: [[String: Any]] = results.map { result in
                let latency = result.latency
                let connect = result.state.connectLatency
                let seconds = Int(result.elapsed.rounded(.up))
                return [
                    "server": result.name,
                    "label": result.label,
                    "endpointUrl": result.endpointUrl,
                    "verdict": Self.verdictKey(result.verdict),
                    "sessions": result.sessions,
                    "sessionsConnected": result.state.sessionsConnected,
                    "sessionsNeverConnected": result.state.sessionsFailed,
                    "sessionsLate": result.state.sessionsLate,
                    "requests": result.state.operations,
                    "requestsPerSecond": result.requestsPerSecond,
                    "latencyMsP50": latency.percentile(0.5),
                    "latencyMsP95": latency.percentile(0.95),
                    "latencyMsP99": latency.percentile(0.99),
                    "latencyMsMax": latency.maxMs,
                    "latencyMsMean": latency.meanMs,
                    "readLatencyMs": Self.percentiles(result.state.readLatency),
                    "browseLatencyMs": Self.percentiles(result.state.browseLatency),
                    "errors": result.state.errors,
                    "errorRate": result.errorRate,
                    "badResults": result.state.badResults,
                    "subscriptionFailures": result.state.subscriptionFailures,
                    "notifications": result.state.notifications,
                    "disconnects": result.state.disconnects,
                    "reconnects": result.state.reconnects,
                    "connectMsMean": connect.meanMs,
                    "connectMsP95": connect.percentile(0.95),
                    "connectMsMax": connect.maxMs,
                    "requestsPerSecondSeries": Array(result.state.operationsPerSecond.prefix(seconds)),
                    "errorsPerSecondSeries": Array(result.state.errorsPerSecond.prefix(seconds)),
                    "notificationsPerSecondSeries": Array(result.state.notificationsPerSecond.prefix(seconds)),
                    "errorMessages": result.state.errorMessages
                ]
            }
            let document: [String: Any] = [
                "startedAt": startedAt.map { ISO8601DateFormatter().string(from: $0) } ?? "",
                "durationSeconds": elapsed,
                "phase": isRunning ? "running" : "finished",
                "settings": [
                    "durationSeconds": run.duration,
                    "sessionsPerServer": run.sessionsPerServer,
                    "readEnabled": run.readEnabled,
                    "readBatchSize": run.readBatchSize,
                    "browseEnabled": run.browseEnabled,
                    "subscriptionEnabled": run.subscriptionEnabled,
                    "monitoredItemsPerSession": run.monitoredItemsPerSession,
                    "samplingIntervalMs": run.samplingInterval,
                    "requestRateLimit": run.requestRateLimit,
                    "readNodeIds": run.readNodeIds
                ] as [String: Any],
                "servers": rows
            ]
            return (try? JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        case .csv:
            var lines = ["server,endpoint_url,verdict,sessions_connected,requests,requests_per_second,p50_ms,p95_ms,p99_ms,max_ms,errors,error_rate,bad_results,notifications,disconnects,reconnects,label,read_p95_ms,browse_p95_ms,connect_mean_ms,connect_p95_ms,subscription_failures"]
            for result in results {
                let latency = result.latency
                let state = result.state
                let fields: [String] = [
                    result.name, result.endpointUrl, Self.verdictKey(result.verdict),
                    "\(state.sessionsConnected)", "\(state.operations)",
                    String(format: "%.1f", result.requestsPerSecond),
                    String(format: "%.2f", latency.percentile(0.5)), String(format: "%.2f", latency.percentile(0.95)),
                    String(format: "%.2f", latency.percentile(0.99)), String(format: "%.2f", latency.maxMs),
                    "\(state.errors)", String(format: "%.4f", result.errorRate),
                    "\(state.badResults)", "\(state.notifications)",
                    "\(state.disconnects)", "\(state.reconnects)",
                    result.label,
                    String(format: "%.2f", state.readLatency.percentile(0.95)),
                    String(format: "%.2f", state.browseLatency.percentile(0.95)),
                    String(format: "%.2f", state.connectLatency.meanMs),
                    String(format: "%.2f", state.connectLatency.percentile(0.95)),
                    "\(state.subscriptionFailures)"
                ]
                lines.append(fields.map(PerformanceTestModel.csvField).joined(separator: ","))
            }
            return Data((lines.joined(separator: "\n") + "\n").utf8)
        }
    }

    private static func percentiles(_ histogram: LatencyHistogram) -> [String: Any] {
        ["count": histogram.total, "p50": histogram.percentile(0.5), "p95": histogram.percentile(0.95),
         "p99": histogram.percentile(0.99), "max": histogram.maxMs]
    }

    private static func verdictKey(_ verdict: Verdict) -> String {
        switch verdict {
        case .running: return "running"
        case .passed: return "passed"
        case .degraded: return "degraded"
        case .failed: return "failed"
        }
    }
}
