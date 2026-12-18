//
//  PerformanceTestModel.swift
//  OPC_player
//
//  Read benchmark (own session) and long-run monitor of one server
//  connection; the model belongs to the connection, not to the window
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import AppKit
import Combine
import Observation
import os

@MainActor
@Observable
final class PerformanceTestModel {
    nonisolated enum Mode: String, CaseIterable, Codable, Sendable {
        case benchmark
        case longRun
    }

    nonisolated struct Settings: Codable, Equatable, Sendable {
        var mode: Mode = .benchmark
        var nodeIds: [String] = ["i=2258"]
        var iterations = 100
        /// 0 = until stopped.
        var duration: TimeInterval = 900
        var interval: TimeInterval = 1

        enum CodingKeys: String, CodingKey {
            case mode, nodeIds, iterations, duration, interval
        }
    }

    /// What the run measured, frozen at its start (the connection can be
    /// edited or pointed elsewhere afterwards).
    struct RunInfo {
        let endpointUrl: String
        let serverName: String
        let securityMode: String
        let securityPolicy: String
        let authentication: String
    }

    enum EndReason: String {
        case completed, stopped, disconnected, serverChanged, sessionFailed
    }

    enum EventKind {
        case lost, lostDuringSleep, reconnecting, restored, connected
        case disconnectedByUser, serverChanged, macSleep, macWake
    }

    struct ConnectionEvent: Identifiable {
        let id = UUID()
        let time: Date
        /// Run time in seconds (chart position).
        let offset: TimeInterval
        let kind: EventKind
        /// Text from the client stack, kept for the export.
        let detail: String?

        var message: String { PerformanceTestModel.message(for: kind) }
    }

    enum Phase: Equatable { case idle, running, finished(cancelled: Bool) }

    /// What a published connection state means for a long run.
    nonisolated enum ConnectionChange: Equatable, Sendable {
        case none
        case disconnectedByUser
        case lost(duringSleep: Bool)
        case connected
        case serverChanged(String)
    }

    private static let settingsKey = "performanceTest.settings"
    private static let maxEvents = 1000
    private static let autosaveInterval: Duration = .seconds(300)
    private static let logger = Logger(subsystem: "com.LucasAapps.iOPCPlayer", category: "performance")

    /// Shared by the models of all connections (stored once).
    var settings: Settings {
        didSet {
            if let data = try? JSONEncoder().encode(settings) {
                defaults.set(data, forKey: Self.settingsKey)
            }
        }
    }

    private(set) var phase: Phase = .idle
    private(set) var endReason: EndReason?
    private(set) var isStopping = false
    /// Settings and target of the shown results; the form may already hold
    /// the next run's settings.
    private(set) var runSettings: Settings?
    private(set) var runInfo: RunInfo?
    private(set) var startedAt: Date?
    /// Run time; time the Mac sleeps is not counted.
    private(set) var elapsed: TimeInterval = 0
    private(set) var stats = PerformanceRunStats(bucketSeconds: 1, keepsSamples: false)
    private(set) var events: [ConnectionEvent] = []
    private(set) var droppedEvents = 0
    private(set) var drops = 0
    /// Drops while the Mac slept or just woke up: not the server's fault.
    private(set) var sleepDrops = 0
    private(set) var reconnects = 0
    /// Seconds the connection was down during the run.
    private(set) var unavailableSeconds: TimeInterval = 0
    /// Long-run slots skipped because a read took longer than the interval.
    private(set) var missedIntervals = 0
    /// Why the benchmark session couldn't be opened or was lost.
    private(set) var errorText: String?

    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var benchmark: BenchmarkSession?
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private var runCancellables = Set<AnyCancellable>()
    @ObservationIgnored private weak var viewModel: MainViewModel?
    @ObservationIgnored private let clock = SuspendingClock()
    @ObservationIgnored private var runStart: SuspendingClock.Instant?
    @ObservationIgnored private var downSince: SuspendingClock.Instant?
    @ObservationIgnored private var downCountsAsUnavailable = true
    @ObservationIgnored private var wasConnected = true
    /// Counted per data batch without re-rendering; published once a second.
    @ObservationIgnored private var pendingNotifications = 0
    @ObservationIgnored private var isAsleep = false
    @ObservationIgnored private var wokeAt: SuspendingClock.Instant?
    @ObservationIgnored private var lastAutosave: SuspendingClock.Instant?
    @ObservationIgnored private let activity = ActivityAssertion()
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let savesReports: Bool
    /// Keeps the report file of this run apart from parallel runs.
    @ObservationIgnored private var runID = UUID()
    /// Where the end of a long run is announced (replaceable in tests).
    @ObservationIgnored var postEndNotice: @MainActor (PerformanceNotifier.Notice) -> Void =
        PerformanceNotifier.postIfInBackground

    /// `defaults`: where the settings are kept; tests pass their own and
    /// turn the saved reports off.
    init(defaults: UserDefaults = .standard, savesReports: Bool = true) {
        self.defaults = defaults
        self.savesReports = savesReports
        settings = Self.loadSettings(from: defaults)
    }

    private static func loadSettings(from defaults: UserDefaults) -> Settings {
        guard let data = defaults.data(forKey: settingsKey) else { return Settings() }
        do {
            return try JSONDecoder().decode(Settings.self, from: data)
        } catch {
            // Keep the unreadable blob instead of overwriting it with defaults.
            logger.error("Performance settings not readable: \(error.localizedDescription, privacy: .public)")
            defaults.set(data, forKey: settingsKey + ".unreadable")
            return Settings()
        }
    }

    /// Picks up settings another connection's model stored meanwhile.
    func reloadSettings() {
        guard !isRunning else { return }
        let stored = Self.loadSettings(from: defaults)
        if stored != settings { settings = stored }
    }

    var isRunning: Bool { phase == .running }
    var service: OPCUAService? { viewModel?.opcuaService }
    var validNodeIds: [OPCUANodeId] { settings.nodeIds.compactMap { OPCUANodeId.parse($0) } }
    var invalidNodeIds: [String] { settings.nodeIds.filter { OPCUANodeId.parse($0) == nil } }
    var canStart: Bool { !isRunning && !validNodeIds.isEmpty && (service?.isConnected ?? false) }
    /// Mode of the shown results: the last run's, the form's before any run.
    var displayMode: Mode { runSettings?.mode ?? settings.mode }

    var progress: Double? {
        guard isRunning, let run = runSettings else { return nil }
        switch run.mode {
        case .benchmark:
            return run.iterations > 0 ? min(Double(stats.attempts) / Double(run.iterations), 1) : 0
        case .longRun:
            return run.duration > 0 ? min(elapsed / run.duration, 1) : nil
        }
    }

    var requestsPerSecond: Double { elapsed > 0 ? Double(stats.requests) / elapsed : 0 }
    var notificationsPerSecond: Double { elapsed > 0 ? Double(stats.notifications) / elapsed : 0 }
    var errorRate: Double { stats.errorRate }

    /// Includes a drop that is still going on.
    var currentUnavailableSeconds: TimeInterval {
        guard isRunning, downCountsAsUnavailable, let downSince else { return unavailableSeconds }
        return unavailableSeconds + BenchmarkSession.seconds(clock.now - downSince)
    }

    var availability: Double {
        elapsed > 0 ? min(1, max(0, 1 - currentUnavailableSeconds / elapsed)) : 1
    }

    var verdict: PerformanceRunStats.Verdict {
        PerformanceRunStats.verdict(isRunning: isRunning, drops: drops, errorRate: stats.errorRate,
                                    badReads: stats.badReads, availability: availability)
    }

    private var isMonitoring: Bool { isRunning && runSettings?.mode == .longRun }

    private var currentOffset: TimeInterval {
        runStart.map { BenchmarkSession.seconds(clock.now - $0) } ?? 0
    }

    // Lifecycle

    /// Binds the model to its connection, once.
    func attach(to viewModel: MainViewModel) {
        guard self.viewModel !== viewModel else { return }
        cancellables.removeAll()
        self.viewModel = viewModel
        let service = viewModel.opcuaService
        wasConnected = service.isConnected
        service.$connectionState
            .dropFirst()
            .sink { [weak self] state in self?.connectionChanged(connected: state.isConnected) }
            .store(in: &cancellables)
        service.$isReconnecting
            .dropFirst()
            .sink { [weak self] reconnecting in
                guard let self, self.isMonitoring, reconnecting else { return }
                self.addEvent(.reconnecting)
            }
            .store(in: &cancellables)
        service.$sessionGeneration
            .dropFirst()
            .sink { [weak self] _ in
                guard let self, self.isMonitoring else { return }
                self.reconnects += 1
                self.addEvent(.restored)
            }
            .store(in: &cancellables)
        service.$latestDataChanges
            .dropFirst()
            .sink { [weak self] batch in
                guard let self, self.isMonitoring, !batch.isEmpty else { return }
                self.pendingNotifications += batch.count
            }
            .store(in: &cancellables)
    }

    /// `@Published` delivers before the new state is stored, so the service's
    /// other properties still describe the change: `disconnect()` clears the
    /// endpoint before it publishes `.disconnected`, a drop keeps it.
    private func connectionChanged(connected: Bool) {
        guard isMonitoring, !isStopping, let service else { return }
        let now = clock.now
        let change = Self.connectionChange(connected: connected, wasConnected: wasConnected,
                                           endpointUrl: service.endpointUrl, runEndpointUrl: runInfo?.endpointUrl,
                                           sleepRelated: isSleepRelated(now))
        wasConnected = connected
        switch change {
        case .none:
            return
        case .disconnectedByUser:
            closeDowntime(at: now)
            addEvent(.disconnectedByUser)
            end(.disconnected)
        case .connected:
            closeDowntime(at: now)
            addEvent(.connected)
        case .serverChanged(let url):
            closeDowntime(at: now)
            addEvent(.serverChanged, detail: url)
            end(.serverChanged)
        case .lost(let duringSleep):
            if duringSleep { sleepDrops += 1 } else { drops += 1 }
            downSince = now
            downCountsAsUnavailable = !duringSleep
            addEvent(duringSleep ? .lostDuringSleep : .lost, detail: service.lastConnectivityMessage)
        }
    }

    /// A cleared endpoint means the app ended the session on purpose
    /// (disconnect, reconnect, another server): the run ends, also when the
    /// connection had already dropped, so this is checked before repeated
    /// states are filtered out.
    nonisolated static func connectionChange(connected: Bool, wasConnected: Bool, endpointUrl: String?,
                                             runEndpointUrl: String?, sleepRelated: Bool) -> ConnectionChange {
        if !connected, endpointUrl == nil { return .disconnectedByUser }
        guard connected != wasConnected else { return .none }
        guard connected else { return .lost(duringSleep: sleepRelated) }
        if let runEndpointUrl, let endpointUrl, endpointUrl != runEndpointUrl { return .serverChanged(endpointUrl) }
        return .connected
    }

    /// Asleep, or awake for less than a minute (network still coming up).
    private func isSleepRelated(_ now: SuspendingClock.Instant) -> Bool {
        isAsleep || wokeAt.map { now - $0 < .seconds(60) } ?? false
    }

    private func closeDowntime(at now: SuspendingClock.Instant) {
        guard let since = downSince else { return }
        if downCountsAsUnavailable { unavailableSeconds += BenchmarkSession.seconds(now - since) }
        downSince = nil
    }

    private func addEvent(_ kind: EventKind, detail: String? = nil) {
        if events.count >= Self.maxEvents {
            events.removeFirst()
            droppedEvents += 1
        }
        events.append(ConnectionEvent(time: Date(), offset: currentOffset, kind: kind, detail: detail))
    }

    func start() {
        guard canStart, let viewModel, let endpoint = viewModel.opcuaService.endpointUrl else { return }
        let service = viewModel.opcuaService
        let settings = self.settings
        let nodes = validNodeIds
        let configuration = viewModel.configuration
        runSettings = settings
        runInfo = RunInfo(endpointUrl: endpoint, serverName: viewModel.connectionDisplayName,
                          securityMode: configuration.securityMode.persistedName,
                          securityPolicy: configuration.securityPolicy,
                          authentication: Self.authenticationKey(configuration.authType))
        let bucketSeconds: TimeInterval = settings.mode == .benchmark ? 1
            : settings.duration > 0 ? max(10, (settings.duration / 120).rounded()) : 60
        stats = PerformanceRunStats(bucketSeconds: bucketSeconds, keepsSamples: settings.mode == .benchmark)
        events = []
        droppedEvents = 0
        drops = 0
        sleepDrops = 0
        reconnects = 0
        unavailableSeconds = 0
        missedIntervals = 0
        errorText = nil
        endReason = nil
        isStopping = false
        downSince = nil
        isAsleep = false
        wokeAt = nil
        pendingNotifications = 0
        wasConnected = service.isConnected
        runID = UUID()
        startedAt = Date()
        elapsed = 0
        let start = clock.now
        runStart = start
        lastAutosave = start
        phase = .running
        activity.begin(reason: String(localized: "OPC UA performance measurement"))
        if settings.mode == .longRun {
            observeSleep()
            if savesReports { Task { await PerformanceNotifier.requestAuthorizationIfNeeded() } }
        }
        startTicker()
        runTask = Task { [weak self] in
            guard let self else { return }
            switch settings.mode {
            case .benchmark:
                let config = StressClientConfig(config: StressTestModel.testSessionConfiguration(configuration).toObjC())
                await self.runBenchmark(nodes: nodes, iterations: settings.iterations, endpoint: endpoint,
                                        config: config, start: start)
            case .longRun:
                await self.runLongRun(settings: settings, nodes: nodes, service: service, start: start)
            }
            self.finish()
        }
    }

    /// Ends after the current read; its session (benchmark) closes too.
    func stop() {
        guard isRunning else { return }
        isStopping = true
        if endReason == nil { endReason = .stopped }
        benchmark?.cancel()
        if runSettings?.mode == .longRun { runTask?.cancel() }
    }

    private func end(_ reason: EndReason) {
        if endReason == nil { endReason = reason }
        stop()
    }

    /// App quit: the run task can't finish anymore, so the report is saved
    /// here and the benchmark session gets a moment to close.
    func stopForTermination() {
        guard isRunning else { return }
        stop()
        let deadline = Date().addingTimeInterval(1)
        while let benchmark, !benchmark.isFinished, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if let benchmark { absorb(benchmark.takeReads()) }
        // Close the run first, so the saved report carries the final phase
        // and verdict instead of a running snapshot.
        finalize()
        autosave(synchronously: true)
    }

    // Run

    private func runBenchmark(nodes: [OPCUANodeId], iterations: Int, endpoint: String, config: StressClientConfig,
                              start: SuspendingClock.Instant) async {
        let session = BenchmarkSession()
        benchmark = session
        session.start(endpointUrl: endpoint, config: config, nodes: nodes, iterations: iterations,
                      clock: clock, start: start)
        // Results are published in batches: re-rendering after every read
        // would slow the app down while it measures.
        while !session.isFinished {
            try? await Task.sleep(for: .milliseconds(250))
            absorb(session.takeReads())
        }
        absorb(session.takeReads())
        if case .finished(let error?) = session.currentState {
            errorText = stats.attempts == 0
                ? String(localized: "The measurement session could not be opened: \(error)")
                : String(localized: "The measurement session was lost: \(error)")
            if endReason == nil { endReason = .sessionFailed }
        }
        benchmark = nil
    }

    private func absorb(_ reads: [BenchmarkSession.Read]) {
        guard !reads.isEmpty else { return }
        var updated = stats
        for read in reads {
            if let ms = read.latencyMs {
                updated.record(latencyMs: ms, badValues: read.badValues, uncertainValues: read.uncertainValues,
                               badStatus: read.badStatus, at: read.offset, now: read.time)
            } else {
                updated.record(error: read.error ?? String(localized: "Read failed"), at: read.offset, now: read.time)
            }
        }
        stats = updated
    }

    /// Reads on the working connection: the latency is what the app sees,
    /// including the wait for the connection's event loop.
    private func runLongRun(settings: Settings, nodes: [OPCUANodeId], service: OPCUAService,
                            start: SuspendingClock.Instant) async {
        let interval = Duration.seconds(max(settings.interval, 0.1))
        let deadline: Duration? = settings.duration > 0 ? .seconds(settings.duration) : nil
        var slot = Duration.zero
        while !Task.isCancelled, endReason == nil {
            if let deadline, clock.now - start >= deadline { break }
            let began = ContinuousClock.now
            do {
                let values = try await service.readValues(of: nodes)
                recordAnswer(values, nodes: nodes, latencyMs: Self.milliseconds(ContinuousClock.now - began))
            } catch {
                stats.record(error: error.localizedDescription, at: currentOffset, now: Date())
            }
            elapsed = currentOffset
            guard !Task.isCancelled, endReason == nil else { break }
            let (next, missed) = PerformanceRunStats.nextSlot(after: slot, now: clock.now - start, interval: interval)
            slot = next
            missedIntervals += missed
            var wake = start + next
            if let deadline { wake = min(wake, start + deadline) }
            try? await Task.sleep(until: wake, clock: clock)
        }
    }

    private func recordAnswer(_ values: [OPCUADataValue], nodes: [OPCUANodeId], latencyMs: Double) {
        let firstBad = values.firstIndex { $0.status.isBad }
        stats.record(latencyMs: latencyMs, badValues: values.count { $0.status.isBad },
                     uncertainValues: values.count { $0.status.isUncertain },
                     badStatus: firstBad.map { BenchmarkSession.badStatusText(values[$0].status, node: nodes, at: $0) },
                     at: currentOffset, now: Date())
    }

    private func finish() {
        // Already closed by stopForTermination().
        guard isRunning else { return }
        finalize()
        autosave()
        if let notice = endNotice { postEndNotice(notice) }
    }

    /// The announcement of the run that just ended (long runs only, not
    /// when the user stopped it).
    var endNotice: PerformanceNotifier.Notice? {
        guard !isRunning, let run = runSettings, let reason = endReason else { return nil }
        return PerformanceNotifier.notice(mode: run.mode, reason: reason, serverName: runInfo?.serverName ?? "",
                                          duration: PerformanceTestView.durationText(elapsed),
                                          availability: availability, drops: drops, errorRate: stats.errorRate)
    }

    /// Ends the run: last notifications and an open outage are counted,
    /// then the phase switches to finished.
    private func finalize() {
        tickTask?.cancel()
        tickTask = nil
        runCancellables.removeAll()
        flushNotifications()
        closeDowntime(at: clock.now)
        elapsed = currentOffset
        let reason = endReason ?? .completed
        endReason = reason
        phase = .finished(cancelled: reason != .completed)
        isStopping = false
        runTask = nil
        activity.end()
    }

    /// Run time, notifications and autosave once a second, also while a
    /// read hangs or the interval is long.
    private func startTicker() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.isRunning else { return }
                self.elapsed = self.currentOffset
                self.flushNotifications()
                if self.runSettings?.mode == .longRun, let last = self.lastAutosave,
                   self.clock.now - last >= Self.autosaveInterval {
                    self.autosave()
                }
            }
        }
    }

    private func flushNotifications() {
        guard pendingNotifications > 0 else { return }
        stats.addNotifications(pendingNotifications, at: currentOffset, now: Date())
        pendingNotifications = 0
    }

    private func observeSleep() {
        let center = NSWorkspace.shared.notificationCenter
        center.publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.isMonitoring else { return }
                self.isAsleep = true
                self.addEvent(.macSleep)
            }
            .store(in: &runCancellables)
        center.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.isMonitoring else { return }
                self.isAsleep = false
                self.wokeAt = self.clock.now
                self.addEvent(.macWake)
            }
            .store(in: &runCancellables)
    }

    private func autosave(synchronously: Bool = false) {
        guard let startedAt, let run = runSettings else { return }
        lastAutosave = clock.now
        guard savesReports else { return }
        RunReportStore.save(report(csv: false), kind: run.mode == .benchmark ? "Benchmark" : "LongRun",
                            startedAt: startedAt, runID: runID,
                            label: runInfo.map { MainViewModel.hostLabel(for: $0.endpointUrl) },
                            synchronously: synchronously)
    }

    // Report

    func report(csv: Bool) -> Data {
        let run = runSettings ?? settings
        let iso = ISO8601DateFormatter()
        if csv {
            var lines = ["bucket_start,requests,errors,p50_ms,p95_ms,max_ms,notifications,bad_reads"]
            for bucket in stats.buckets {
                let h = bucket.histogram
                lines.append([iso.string(from: bucket.start), "\(h.total)", "\(bucket.errors)",
                              String(format: "%.2f", h.percentile(0.5)), String(format: "%.2f", h.percentile(0.95)),
                              String(format: "%.2f", h.maxMs), "\(bucket.notifications)", "\(bucket.badReads)"]
                    .joined(separator: ","))
            }
            lines.append("")
            lines.append("event_time,event,message,detail")
            for event in events {
                lines.append([iso.string(from: event.time), Self.eventKey(event.kind), event.message, event.detail ?? ""]
                    .map(Self.csvField).joined(separator: ","))
            }
            lines.append("")
            lines.append("key,value")
            for (key, value) in metadata(run: run) {
                lines.append([key, value].map(Self.csvField).joined(separator: ","))
            }
            return Data((lines.joined(separator: "\n") + "\n").utf8)
        }
        let histogram = stats.histogram
        var document: [String: Any] = [
            "startedAt": startedAt.map { iso.string(from: $0) } ?? "",
            "mode": run.mode.rawValue,
            "nodeIds": run.nodeIds,
            "intervalSeconds": run.interval,
            "iterations": run.iterations,
            "plannedDurationSeconds": run.duration,
            "durationSeconds": elapsed,
            "phase": isRunning ? "running" : "finished",
            "snapshot": isRunning,
            "endedReason": endReason?.rawValue ?? "",
            "requests": stats.requests,
            "errors": stats.errors,
            "badReads": stats.badReads,
            "uncertainReads": stats.uncertainReads,
            "errorRate": stats.errorRate,
            "requestsPerSecond": requestsPerSecond,
            "latencyMs": ["p50": histogram.percentile(0.5), "p95": histogram.percentile(0.95),
                          "p99": histogram.percentile(0.99), "max": histogram.maxMs, "mean": histogram.meanMs],
            "notifications": stats.notifications,
            "connectionDrops": drops,
            "dropsWhileAsleep": sleepDrops,
            "reconnects": reconnects,
            "missedIntervals": missedIntervals,
            "unavailableSeconds": currentUnavailableSeconds,
            "availability": availability,
            "verdict": Self.verdictKey(verdict),
            "bucketSeconds": stats.bucketSeconds,
            "buckets": stats.buckets.map { bucket -> [String: Any] in
                ["start": iso.string(from: bucket.start), "requests": bucket.histogram.total, "errors": bucket.errors,
                 "badReads": bucket.badReads, "p50": bucket.histogram.percentile(0.5),
                 "p95": bucket.histogram.percentile(0.95), "max": bucket.histogram.maxMs,
                 "notifications": bucket.notifications]
            },
            "events": events.map { event -> [String: Any] in
                ["time": iso.string(from: event.time), "kind": Self.eventKey(event.kind),
                 "message": event.message, "detail": event.detail ?? ""]
            },
            "eventsDropped": droppedEvents,
            "errorMessages": stats.lastErrors
        ]
        for (key, value) in metadata(run: run) where document[key] == nil { document[key] = value }
        return (try? JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    private func metadata(run: Settings) -> [(String, String)] {
        let bundle = Bundle.main
        let version = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
            + " (" + (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") + ")"
        return [
            ("endpointUrl", runInfo?.endpointUrl ?? ""),
            ("serverName", runInfo?.serverName ?? ""),
            ("securityMode", runInfo?.securityMode ?? ""),
            ("securityPolicy", runInfo?.securityPolicy ?? ""),
            ("authentication", runInfo?.authentication ?? ""),
            ("measurement", run.mode == .benchmark ? "dedicatedSession" : "workingConnection"),
            ("appVersion", version)
        ]
    }

    static func message(for kind: EventKind) -> String {
        switch kind {
        case .lost: return String(localized: "Connection lost")
        case .lostDuringSleep: return String(localized: "Connection lost while the Mac was asleep")
        case .reconnecting: return String(localized: "Reconnecting…")
        case .restored: return String(localized: "Subscriptions restored on the new session")
        case .connected: return String(localized: "Connected again")
        case .disconnectedByUser: return String(localized: "Disconnected in the main window; the run ended")
        case .serverChanged: return String(localized: "Connected to a different server; the run ended")
        case .macSleep: return String(localized: "The Mac went to sleep")
        case .macWake: return String(localized: "The Mac woke up")
        }
    }

    private static func eventKey(_ kind: EventKind) -> String {
        switch kind {
        case .lost: return "lost"
        case .lostDuringSleep: return "lostDuringSleep"
        case .reconnecting: return "reconnecting"
        case .restored: return "restored"
        case .connected: return "connected"
        case .disconnectedByUser: return "disconnectedByUser"
        case .serverChanged: return "serverChanged"
        case .macSleep: return "macSleep"
        case .macWake: return "macWake"
        }
    }

    private static func verdictKey(_ verdict: PerformanceRunStats.Verdict) -> String {
        switch verdict {
        case .running: return "running"
        case .stable: return "stable"
        case .degraded: return "degraded"
        case .unstable: return "unstable"
        }
    }

    private static func authenticationKey(_ type: OPCUAClientConfiguration.AuthenticationType) -> String {
        switch type {
        case .anonymous: return "anonymous"
        case .userPassword: return "userPassword"
        case .certificate: return "certificate"
        }
    }

    static func csvField(_ value: String) -> String {
        guard value.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        BenchmarkSession.seconds(duration) * 1000
    }
}

/// Fields missing in older saved settings get their default instead of
/// discarding everything; an unknown mode only resets the mode.
extension PerformanceTestModel.Settings {
    nonisolated init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Self()
        mode = (try? container.decodeIfPresent(PerformanceTestModel.Mode.self, forKey: .mode)) ?? defaults.mode
        nodeIds = (try? container.decodeIfPresent([String].self, forKey: .nodeIds)) ?? defaults.nodeIds
        iterations = (try? container.decodeIfPresent(Int.self, forKey: .iterations)) ?? defaults.iterations
        duration = (try? container.decodeIfPresent(TimeInterval.self, forKey: .duration)) ?? defaults.duration
        interval = (try? container.decodeIfPresent(TimeInterval.self, forKey: .interval)) ?? defaults.interval
    }
}
